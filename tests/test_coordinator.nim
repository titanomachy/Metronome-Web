## Run: nimble testCoordinator
import std/[atomics, httpclient, json, net, os, strutils, unittest]
import mummy
import ../src/[cluster_models, coordinator, coordinator_config]

type
  ServeArgs = object
    config: CoordinatorConfig
    serverSlot: ptr Atomic[pointer]

proc runServerThread(args: ServeArgs) {.thread.} =
  # Under --mm:orc, MummyNG destroys server[] (including closure environments) on
  # the thread calling serve(); construct the server on that same thread.
  let server = newCoordinatorServer(args.config)
  args.serverSlot[].store(cast[pointer](server), moRelease)
  server.serve(Port(args.config.listenPort), args.config.listenHost)

proc reserveLoopbackPort(): int =
  let sock = newSocket()
  defer: sock.close()
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, port) = sock.getLocalAddr()
  int(port)

proc fetchWithRetry(url: string; attempts = 40): Response =
  var lastError = ""
  for _ in 0 ..< attempts:
    let client = newHttpClient(timeout = 1000)
    try:
      let response = client.get(url)
      client.close()
      return response
    except CatchableError as exc:
      lastError = exc.msg
      client.close()
      sleep(25)
  raise newException(IOError, "Loopback coordinator request failed for " & url & ": " & lastError)

suite "Coordinator configuration (nim-confutils + TOML)":
  test "loads defaults, TOML file values, and CLI overrides":
    let defaults = loadCoordinatorConfig(@[])
    check defaults.listenHost == DefaultCoordinatorHost
    check defaults.listenPort == DefaultCoordinatorPort
    check defaults.clusterId == DefaultCoordinatorClusterId
    check defaults.workerThreads == DefaultCoordinatorWorkerThreads

    let tomlPath = "build/tests/coordinator_test.toml"
    createDir("build/tests")
    writeFile(tomlPath, """
listen-host = "127.0.0.1"
listen-port = 18091
cluster-id = "prod-eu"
database-path = "build/tests/coord.db"
worker-threads = 2
""")
    defer:
      if fileExists(tomlPath): removeFile(tomlPath)

    let fromToml = loadCoordinatorConfig(@["--config-file=" & tomlPath])
    check fromToml.listenPort == 18091
    check fromToml.clusterId == "prod-eu"
    check fromToml.databasePath == "build/tests/coord.db"
    check fromToml.workerThreads == 2

    let overridden = loadCoordinatorConfig(@[
      "--config-file=" & tomlPath,
      "--listen-port=18092",
      "--cluster-id=staging-nl"
    ])
    check overridden.listenPort == 18092
    check overridden.clusterId == "staging-nl"
    check overridden.workerThreads == 2

  test "rejects invalid coordinator configuration":
    expect ValueError:
      discard loadCoordinatorConfig(@["--listen-port=70000"])
    expect ValueError:
      discard loadCoordinatorConfig(@["--cluster-id=bad id"])
    expect ValueError:
      discard loadCoordinatorConfig(@["--worker-threads=0"])

suite "Coordinator MummyNG + Sarcophagus loopback smoke test":
  test "serves typed JSON routes over loopback and shuts down cleanly":
    let port = reserveLoopbackPort()
    let config = loadCoordinatorConfig(@[
      "--listen-host=127.0.0.1",
      "--listen-port=" & $port,
      "--cluster-id=smoke-cluster",
      "--worker-threads=2"
    ])
    var serverSlot: Atomic[pointer]
    serverSlot.store(nil)
    var worker: Thread[ServeArgs]
    createThread(worker, runServerThread, ServeArgs(
      config: config,
      serverSlot: addr serverSlot
    ))
    defer:
      for _ in 0 ..< 100:
        let raw = serverSlot.load(moAcquire)
        if raw != nil:
          cast[Server](raw).close()
          break
        sleep(10)
      joinThread(worker)

    let health = fetchWithRetry("http://127.0.0.1:" & $port & "/healthz")
    check health.code == Http200
    check health.headers["content-type"].toLowerAscii.contains("application/json")
    let healthJson = parseJson(health.body)
    check healthJson["status"].getStr == "ok"
    check healthJson["apiVersion"].getInt == ClusterApiVersion
    check healthJson["clusterId"].getStr == "smoke-cluster"

    let info = fetchWithRetry("http://127.0.0.1:" & $port & "/api/v1/cluster/info")
    check info.code == Http200
    let infoJson = parseJson(info.body)
    check infoJson["apiVersion"].getInt == ClusterApiVersion
    check infoJson["catalogSchemaVersion"].getInt == ClusterCatalogSchemaVersion
    check infoJson["clusterId"].getStr == "smoke-cluster"

    let missing = fetchWithRetry("http://127.0.0.1:" & $port & "/api/v1/does-not-exist")
    check missing.code == Http404

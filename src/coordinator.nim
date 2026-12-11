## Multi-site Metronome coordinator HTTP service built on MummyNG, Sarcophagus,
## and nim-confutils. Terminate TLS in Caddy in front of this listener.
import std/[net, posix]
import mummy
import sarcophagus
import cluster_models, coordinator_config

const
  CoordinatorMaxHeadersLen* = 8 * 1024
  CoordinatorMaxBodyLen* = 1024 * 1024

type
  CoordinatorHealthResponse* = object
    status*: string
    apiVersion*: int
    clusterId*: string

  ClusterInfoResponse* = object
    apiVersion*: int
    catalogSchemaVersion*: int
    clusterId*: string

proc buildCoordinatorRouter*(config: CoordinatorConfig): ApiRouter =
  validateCoordinatorConfig(config)
  let clusterId = config.clusterId
  result = initApiRouter(
    title = "Metronome Coordinator API",
    version = $ClusterApiVersion & ".0.0"
  )

  proc healthHandler(): CoordinatorHealthResponse {.gcsafe.} =
    CoordinatorHealthResponse(
      status: "ok",
      apiVersion: ClusterApiVersion,
      clusterId: clusterId
    )

  proc infoHandler(): ClusterInfoResponse {.gcsafe.} =
    ClusterInfoResponse(
      apiVersion: ClusterApiVersion,
      catalogSchemaVersion: ClusterCatalogSchemaVersion,
      clusterId: clusterId
    )

  result.get(
    "/healthz",
    healthHandler,
    summary = "Coordinator liveness probe"
  )
  result.get(
    "/api/v1/cluster/info",
    infoHandler,
    summary = "Coordinator API version and cluster identity"
  )

proc newCoordinatorServer*(config: CoordinatorConfig): Server =
  let router = buildCoordinatorRouter(config)
  newServer(
    router.toMummyHandler(),
    workerThreads = config.workerThreads,
    maxHeadersLen = CoordinatorMaxHeadersLen,
    maxBodyLen = CoordinatorMaxBodyLen
  )

when isMainModule:
  var activeServer: Server

  proc handleShutdownSignal(sig: cint) {.noconv.} =
    if activeServer != nil:
      activeServer.close()

  let config = loadCoordinatorConfig(quitOnFailure = true)
  activeServer = newCoordinatorServer(config)
  signal(SIGINT, handleShutdownSignal)
  signal(SIGTERM, handleShutdownSignal)
  echo "Metronome coordinator listening on http://" & config.listenHost & ":" &
    $config.listenPort & " (cluster=" & config.clusterId & ")"
  activeServer.serve(Port(config.listenPort), config.listenHost)

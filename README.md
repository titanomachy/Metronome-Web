# Metronome Web

![Metronome Web example application](./assets/screenshot-metronome-dashboard.png)

![Metronome Web example application](./assets/screenshot-metronome-jobs.png)

A functional example scheduler dashboard for [Metronome](https://github.com/titanomachy/Metronome).

The example is for showing the core functionality of the Metronome library.

Jobs can run a program or shell command on their scheduled fire time or through
the **Trigger Now** action. Configure the command and, optionally, its working
directory in the job editor. The process runs with the same operating-system
account and environment as Metronome Web; its stdout, stderr, duration, and exit
status are persisted in the run history and runtime logs.

Commands are trusted administrator input and are evaluated by the host system
shell. Keep the dashboard bound to localhost or protect it with authentication
and network access controls before exposing it to another machine.

There are already many job schedulers around in other languages, but the Metronome library is exclusively made for the Nim programming language.

The application uses:

- Metronome 0.5.0 or newer for interval, cron, OnCalendar, and one-shot scheduling
- Karax for server-rendered frontend components
- Prologue for HTTP routing and static assets
- HTMX for live search, refreshes, lifecycle actions, DSL previews, and playground deployment
- Tailwind CSS v4 for the compiled design system
- SQLite for jobs, executions, and runtime logs
- Apache ECharts for the graphs

## Run locally

Nim 2.2.10 or newer, Node.js, npm, SQLite development libraries, and a C compiler are required.

```bash
git clone https://github.com/titanomachy/Metronome-Web.git
cd Metronome-Web

# Install the declared backend and frontend dependencies.
nimble install -d
npm install

# Build both assets and the server.
npm run build:css
nimble build

./metronome_web
```

Then open <http://127.0.0.1:8080>.

## Useful commands

```bash
npm run watch:css  # rebuild Tailwind while editing
nimble typecheck   # compile-check the application
nimble test        # exercise SQLite persistence
```

Environment variables:

- `HOST` — bind address, default `127.0.0.1`
- `PORT` — HTTP port, default `8080`
- `METRONOME_DB` — SQLite path, default `metronome.db`
- `PROLOGUE_DEBUG` — set to `true` for Prologue debug mode

The Prologue standard async backend is selected in `config.nims` so request handlers and Metronome share one async dispatcher. This keeps live scheduler introspection and lifecycle actions consistent.

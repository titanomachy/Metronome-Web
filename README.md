# Metronome Web

![Metronome Web example application](./assets/screenshot-metronome-dashboard.png)

![Metronome Web example application](./assets/screenshot-metronome-jobs.png)

A partly functional example scheduler dashboard for [Metronome](https://github.com/titanomachy/Metronome). Not all parts of this application are functional which is done on purpose.

The example is here to show the core functionality of the Metronome library.

Scheduling jobs and running them on the scheduled times does work though. Referencing a task or running a program is not implemented. Although that would be fairly easy to implement.

There are already many job schedulers around in other languages, but the Metronome library is exclusively made for the Nim programming language.

The application uses:

- Metronome at the current `#head` for interval, cron, OnCalendar, and one-shot scheduling
- Karax for server-rendered frontend components
- Prologue for HTTP routing and static assets
- HTMX for live search, refreshes, lifecycle actions, DSL previews, and playground deployment
- Tailwind CSS v4 for the compiled design system
- SQLite for jobs, executions, and runtime logs
- Apache ECharts for the graphs

## Run locally

Nim 2.2.10 or newer, Node.js, npm, SQLite development libraries, and a C compiler are required.

```bash
# Install Metronome HEAD and the frontend dependencies.
nimble install metronome@#head
npm install

# Build both assets and the server.
npm run build:css
nimble build

./metronome_web
```

Then open <http://127.0.0.1:8080>.

Run `nimble install metronome@#head` again whenever you want to refresh the
moving Metronome HEAD revision.

## Useful commands

```bash
npm run watch:css  # rebuild Tailwind while editing
nimble check       # type-check the application
nimble test        # exercise SQLite persistence
```

Environment variables:

- `HOST` — bind address, default `127.0.0.1`
- `PORT` — HTTP port, default `8080`
- `METRONOME_DB` — SQLite path, default `metronome.db`
- `PROLOGUE_DEBUG` — set to `true` for Prologue debug mode

The Prologue standard async backend is selected in `config.nims` so request handlers and Metronome share one async dispatcher. This keeps live scheduler introspection and lifecycle actions consistent.

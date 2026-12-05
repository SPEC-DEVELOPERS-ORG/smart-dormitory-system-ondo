# Smart Dormitory System (OnDo) — Backend

The **single, centralized backend** for Smart Dormitory System (OnDo). Both the [dashboard](../dashboard) and [frontend](../frontend) connect to this same backend — do not create separate backends for them.

## Responsibilities

- **Database** — data models, migrations, and persistence.
- **Authentication & authorization** — identity, sessions/tokens, and permission checks.
- **Shared services & modules** — reusable domain and infrastructure logic.
- **APIs** — the contract consumed by both the dashboard and frontend.
- **Core business logic** — the single source of truth for all rules.

## Environment

Uses its own `.env` (see `.env.example` once added). Keep secrets out of version control.

## Status

🚧 To be initialized by mentors. Keep the implementation clean and modular.

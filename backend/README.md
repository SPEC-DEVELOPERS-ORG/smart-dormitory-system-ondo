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


## Technology Stack

- Node.js
- Express.js
- MySQL
- MySQL2

## project structure


- `src/config/` – Application and database configuration.
- `src/models/` – Database models.
- `src/controllers/` – Request handling.
- `src/services/` – Business logic.
- `src/routes/` – API endpoints.
- `src/middleware/` – Shared middleware.
- `src/validators/` – Request validation.
- `src/utils/` – Reusable utilities.
- `tests/` – Automated tests.
- `migrations/` – Database migrations.
- `seeders/` – Initial database data.


## Installation

```bash
npm install
```

## Development

```bash
npm run dev
```

## Production

```bash
npm start
```

## API Health Check

Verify that the server is running and responsive:

- **Method & Path:** `GET /api/health`
- **Authentication:** None
- **Success Response (`200 OK`):**

```json
{
  "success": true,
  "message": "OnDo Backend is running",
  "status": "healthy"
}
```




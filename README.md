# Smart Dormitory System (OnDo)

A smart dormitory management system that modernizes how campus housing is managed and experienced.

## Overview

OnDo digitizes dormitory operations for students and administrators:

- **Room & allocation** — manage rooms, assignments, and occupancy.
- **Requests & maintenance** — report and track issues and repairs.
- **Access & security** — smart entry and visitor management.
- **Announcements** — notices, rules, and community updates.
- **Billing** — fees, payments, and records.

## Status

🚧 Early development — structure and features are being defined.

## Getting Started

Setup and usage instructions will be added as the project evolves.

## Maintained by

[SPEC Developers](https://github.com/SPEC-DEVELOPERS-ORG)

## Project Structure

This project is organized as a monorepo with three applications sharing **one** centralized backend:

```
smart-dormitory-system-ondo/
├── backend/     # Database, auth, shared services, APIs, core business logic (single source of truth)
├── dashboard/   # Admin dashboard — own env config, administrative operations
└── frontend/    # User-facing app — user interactions and role-based access control (RBAC)
```

> **Important:** The dashboard and frontend both connect to the **same** backend. Do not create separate backends for them.

Mentors initialize each of the three applications and keep the implementation clean.

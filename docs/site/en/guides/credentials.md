---
title: Credentials
description: Store what nodes need to reach email, S3, FTP, databases, AI providers and the integrations you install, encrypted.
sidebar:
  order: 1
---

A credential holds what a node needs to reach a service: a token, a password, a key. Create them in **Credentials**, then pick one in the node's **Credential** field.

- Values are encrypted with a key derived from the server's `SECRET_KEY_BASE`. A flow keeps only the credential's name, so exporting a flow, or reading its run, never shows a secret.
- A credential belongs to a workspace, and only its flows use it. A system admin can create **shared** credentials, which every workspace can use but nobody else can change.
- Editors and admins create and change credentials. See [Workspaces and roles](/docs/concepts/workspaces/#credentials).
- Deleting a credential stops every flow that uses it, so the page asks first.

## Email

Sending and reading are two credentials.

**Email (SMTP)**, to send: **Host**, **Port** (587 by default), **Username**, **Password** and **From address**. With Gmail, use `smtp.gmail.com` and an [app password](https://myaccount.google.com/apppasswords), not your own.

**Email (IMAP)**, to read: **Host**, **Port** (993) and the account's **Username** and **Password**. It only connects over TLS. With Gmail, `imap.gmail.com` and an app password.

## S3

**Access key ID**, **Secret access key**, **Region** and, for services other than AWS, **Endpoint**.

| Service | Endpoint | Region |
| --- | --- | --- |
| AWS S3 | blank | Your bucket's, like `us-east-1` |
| Cloudflare R2 | `https://<account id>.r2.cloudflarestorage.com` | `auto` |
| MinIO | Your server, like `https://minio.example.com` | `us-east-1` |
| DigitalOcean Spaces | `https://<region>.digitaloceanspaces.com` | Like `nyc3` |
| Backblaze B2 | `https://s3.<region>.backblazeb2.com` | Like `us-west-004` |

Give the key only the buckets and actions the flows need.

## FTP

**Host**, **Port** (21), **Username** and **Password**. Paths in the FTP nodes start from the folder this account starts in.

## Databases

Each database has its own credential: **SQL database** (PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, SQLite), **MongoDB**, **Redis**, **Cassandra or ScyllaDB** and **Neo4j**. The form says what each needs, and [Databases](/docs/guides/databases/) explains them.

## Installed integrations

An integration you install from **Integrations**, like Slack, Google Sheets or Notion, brings its own credential, named after the service. Its form says what to fill in, and links to where the service gives it. Some connect with **Connect**, which opens the service's sign-in instead.

## AI provider

**Provider** (Google, OpenAI, Anthropic, xAI or an OpenAI-compatible server) and **API key**. An OpenAI-compatible server also takes its **Server address**, and optionally a **Model**. See [AI providers](/docs/guides/ai-providers/).

## If the server's secret changes

Every credential is encrypted with `SECRET_KEY_BASE`. If it changes, they all stop working and have to be entered again, so back it up with your data, and give the UI and the workers the same one.

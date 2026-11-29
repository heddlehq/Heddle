---
title: Credenciais
description: Guarde, criptografado, o que os nós precisam para acessar email, S3, FTP, bancos de dados, provedores de IA e as integrações que você instala.
sidebar:
  order: 1
---

Uma credencial guarda o que um nó precisa para acessar um serviço: um token, uma senha, uma chave. Crie em **Credentials** e escolha no campo **Credential** do nó.

- Os valores são criptografados com uma chave derivada do `SECRET_KEY_BASE` do servidor. Um fluxo guarda só o nome da credencial, então exportar um fluxo, ou ler uma execução, nunca mostra um segredo.
- Uma credencial pertence a um workspace, e só os fluxos dele usam. Um admin do sistema pode criar credenciais **compartilhadas**, que todo workspace usa mas ninguém mais muda.
- Editores e admins criam e mudam credenciais. Veja [Workspaces e papéis](/pt/docs/concepts/workspaces/#credenciais).
- Apagar uma credencial para todo fluxo que a usa, então a página pergunta antes.

## Email

Mandar e ler são duas credenciais.

**Email (SMTP)**, para mandar: **Host**, **Port** (587 por padrão), **Username**, **Password** e **From address**. No Gmail, use `smtp.gmail.com` e uma [senha de app](https://myaccount.google.com/apppasswords), não a sua.

**Email (IMAP)**, para ler: **Host**, **Port** (993) e o **Username** e **Password** da conta. Só conecta por TLS. No Gmail, `imap.gmail.com` e uma senha de app.

## S3

**Access key ID**, **Secret access key**, **Region** e, para serviços que não são a AWS, **Endpoint**.

| Serviço | Endpoint | Region |
| --- | --- | --- |
| AWS S3 | em branco | A do seu bucket, como `sa-east-1` |
| Cloudflare R2 | `https://<account id>.r2.cloudflarestorage.com` | `auto` |
| MinIO | Seu servidor, como `https://minio.example.com` | `us-east-1` |
| DigitalOcean Spaces | `https://<região>.digitaloceanspaces.com` | Como `nyc3` |
| Backblaze B2 | `https://s3.<região>.backblazeb2.com` | Como `us-west-004` |

Dê à chave só os buckets e as ações de que os fluxos precisam.

## FTP

**Host**, **Port** (21), **Username** e **Password**. Os caminhos dos nós de FTP partem da pasta em que essa conta começa.

## Bancos de dados

Cada banco tem a sua credencial: **SQL database** (PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, SQLite), **MongoDB**, **Redis**, **Cassandra or ScyllaDB** e **Neo4j**. O formulário diz o que cada uma pede, e [Bancos de dados](/pt/docs/guides/databases/) explica.

## Integrações instaladas

Uma integração que você instala em **Integrações**, como Slack, Google Sheets ou Notion, traz a sua própria credencial, com o nome do serviço. O formulário dela diz o que preencher e onde o serviço dá cada valor. Algumas conectam pelo **Connect**, que abre o login do serviço.

## Provedor de IA

**Provider** (Google, OpenAI, Anthropic, xAI ou um servidor compatível com OpenAI) e **API key**. Um servidor compatível também pede o **Server address**, e opcionalmente um **Model**. Veja [Provedores de IA](/pt/docs/guides/ai-providers/).

## Se o segredo do servidor mudar

Toda credencial é criptografada com o `SECRET_KEY_BASE`. Se ele mudar, todas param de funcionar e precisam ser cadastradas de novo, então faça backup dele junto com os dados, e dê o mesmo para a interface e os workers.

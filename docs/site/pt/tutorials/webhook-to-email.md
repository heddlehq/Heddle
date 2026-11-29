---
title: Webhook para e-mail
description: Receba leads do formulário do site, mande um e-mail ao time de vendas e responda ao formulário se deu certo.
sidebar:
  order: 1
---

Um formulário no seu site manda cada lead novo para o Heddle. O Heddle manda um e-mail para **vendas@** e responde ao formulário, que pode mostrar "obrigado" ou um erro.

**Você vai usar** [Webhook](/pt/docs/nodes/webhook/), [Email: Send Email](/pt/docs/nodes/email-send-email/), [Respond to Webhook](/pt/docs/nodes/respond-to-webhook/).

<!-- flow:webhook-to-email -->

## Antes de começar

Crie uma credencial **Email (SMTP)** para o endereço que vai mandar o e-mail. Veja [Credenciais](/pt/docs/guides/credentials/#email).

## 1. Receba o formulário

Crie um fluxo chamado `Novos leads por e-mail` e adicione um **Webhook**:

| Campo | Valor |
| --- | --- |
| Method | `POST` |
| Path | `/leads` |

O endereço dele é `https://seu-heddle/api/flows/<id do fluxo>/webhook/leads`, e o id do fluxo é o número na URL do editor.

## 2. Avise o time

Adicione um **Email: Send Email** depois do Webhook:

| Campo | Valor |
| --- | --- |
| Credential | Sua credencial de e-mail |
| To | `vendas@example.com` |
| Subject | `Novo lead: {{body.name}}` |
| Message | `Novo lead: {{body.name}} <{{body.email}}> da {{body.company}}` |

`{{body.name}}` lê o `name` que o formulário mandou. Veja [Dados numa execução](/pt/docs/concepts/context/).

## 3. Responda ao formulário

O formulário espera uma resposta, então dê uma nos dois casos:

1. Adicione um **Respond to Webhook** na saída `success` do e-mail, com **Status** `200` e **Body** `{"ok": true}`.
2. Adicione outro na saída `error`, com **Status** `502` e **Body** `{"ok": false, "error": "{{result.error}}"}`.

Como a saída de erro está conectada, uma falha no e-mail não derruba a execução: ela responde ao formulário.

## 4. Teste

Aperte **Run Flow**. Um fluxo que começa num Webhook pede a requisição para testar. Mande um corpo JSON:

```json
{"name": "Ana Souza", "email": "ana@example.com", "company": "Acme"}
```

O e-mail chega em vendas@, e o inspetor mostra o que o fluxo teria respondido.

## 5. Coloque no ar

Aperte **Publish**. A partir de agora, as chamadas chegam na versão publicada:

```bash
curl -X POST https://seu-heddle/api/flows/12/webhook/leads \
  -H "Content-Type: application/json" \
  -d '{"name": "Ana Souza", "email": "ana@example.com", "company": "Acme"}'
```

```json
{"ok": true}
```

## Indo além

- Guarde cada lead também: um [SQL: Insert Rows](/pt/docs/nodes/sql-insert-rows/) ou [Spool: Insert Rows](/pt/docs/nodes/spool-insert-rows/) antes do e-mail.
- Aceite só o seu formulário: [confira um cabeçalho secreto](/pt/docs/guides/starting-flows/#conferindo-quem-chama).
- Saiba quando quebrar: adicione um [fluxo de erro](/pt/docs/guides/error-handling/#fluxos-de-erro).

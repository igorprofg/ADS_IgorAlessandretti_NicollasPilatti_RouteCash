# Route Cash — Relatório técnico final de integração com o Asaas

**Autor:** Nicollas Pilatti  
**Data:** 30 de novembro de 2026  
**Projeto:** Route Cash — Gestão financeira para motoristas de aplicativo  
**Assunto:** Integração de pagamentos recorrentes, assinatura, webhooks, autorização de acesso e testes de validação  
**Ambiente dos testes:** Asaas Sandbox; backend NestJS/Node.js; Prisma ORM; PostgreSQL em Docker; aplicativo Flutter em dispositivo físico; ngrok para exposição temporária do webhook.  
**Status:** Fluxos principais de integração e cobrança **validados em ambiente de testes**, conforme evidências descritas abaixo.

---

## 1. Resumo executivo

A integração do Route Cash com o Asaas foi implementada para automatizar a contratação de planos e o controle de acesso às funcionalidades do sistema. O motorista seleciona um plano e conclui o pagamento em um checkout externo. O Asaas comunica os eventos financeiros ao backend por **webhooks**, e o Route Cash atualiza o banco de dados, a situação da assinatura e sua vigência.

Entre **25 e 30/11/2026**, foram corrigidos problemas de entrega e processamento de webhooks, reforçadas as validações de associação entre cobrança e usuário e realizados testes de contratação, pagamento, renovação antecipada, cancelamento, bloqueio de lançamentos e idempotência. Também foi diagnosticada e corrigida uma falha de compilação do aplicativo Flutter que impedia a verificação da autorização offline Ed25519.

Os resultados confirmam que, **nos cenários testados no Sandbox**, o sistema recebe confirmações legítimas, registra pagamentos, altera o estado das assinaturas e impede a duplicação de efeitos ao receber novamente o mesmo evento. Isso **não equivale** a certificar todos os cenários possíveis em produção: alguns testes adicionais estão registrados na seção 11.

## 2. Objetivos

- Automatizar a contratação de planos por checkout de pagamento recorrente.
- Relacionar corretamente o cliente e a assinatura interna aos registros do Asaas.
- Ativar acesso somente após confirmação válida de pagamento.
- Registrar novas cobranças e renovar o período de acesso quando o pagamento correspondente for confirmado.
- Refletir cancelamentos externos no banco e nas regras de acesso do aplicativo.
- Tratar eventos duplicados, atrasados e fora de ordem, preservando a integridade financeira.
- Manter o uso offline autorizado do Flutter por período limitado e com verificação criptográfica.

## 3. Arquitetura da solução

| Componente | Tecnologia | Responsabilidade |
|---|---|---|
| Aplicativo mobile | Flutter / Dart | Exibir planos e estado da assinatura, controlar autorização para novos lançamentos, armazenar dados locais e sincronizá-los |
| Backend | Node.js / NestJS | Autenticação, regras de negócio, contratação, validações e processamento de eventos do Asaas |
| Persistência | PostgreSQL + Prisma ORM | Armazenamento de usuários, planos, assinaturas, pagamentos e eventos de webhook |
| Gateway | Asaas Sandbox | Cadastro de Customer, checkout, cobranças recorrentes, confirmação de pagamento e comunicação de eventos |
| Canal de webhook | ngrok durante o desenvolvimento | Exposição de `POST /webhooks/asaas` ao Asaas enquanto o NestJS roda localmente |
| Autorização offline | Ed25519 + armazenamento seguro no Flutter | Emissão e verificação local de autorização assinada e com prazo limitado |

**Identificadores essenciais:**

| Identificador | Local | Finalidade |
|---|---|---|
| `id_usuario` | Route Cash | Identidade interna do motorista |
| `asaas_customer_id` | Usuário / Asaas | Associação entre motorista e Customer externo |
| `id_assinatura` | Route Cash | Identificador UUID da contratação local |
| `asaas_checkout_id` | Assinatura | Identificação do checkout que originou a contratação |
| `asaas_subscription_id` | Assinatura | Identificação da recorrência gerida pelo Asaas |
| `asaas_payment_id` | Pagamento | Identificação de cada cobrança individual |
| `id_evento` | EventoWebhook | Identificação única da mensagem enviada pelo Asaas |

Os identificadores têm papéis diferentes. **`subscription_id` não é o mesmo que `payment_id`**: uma recorrência pode gerar diversas cobranças ao longo do tempo. O backend não deve relacionar uma cobrança a qualquer usuário apenas por coincidência de valor, nome ou data.

## 4. Fluxo de contratação e ativação

1. O usuário autenticado escolhe um plano no Route Cash.
2. `AssinaturasService.contratarComAsaas()` valida o plano e verifica contratações já existentes.
3. `AsaasService.obterOuCriarCliente()` consulta os dados do usuário e reutiliza, recupera ou cadastra o respectivo **Customer** no Asaas.
4. O backend cria ou reutiliza uma assinatura local **`PENDENTE`**, vinculada ao usuário.
5. `AsaasService.criarCheckoutAssinatura()` envia ao Asaas os dados da contratação, incluindo valor, periodicidade, Customer e `externalReference` referente à assinatura interna.
6. O checkout é vinculado ao registro local pelo campo `asaas_checkout_id` e sua URL é entregue ao aplicativo.
7. Após o pagamento, o Asaas envia eventos ao endpoint `POST /webhooks/asaas`.
8. O backend valida a autenticidade da comunicação, armazena o evento e posteriormente executa a regra financeira correspondente.
9. O evento `CHECKOUT_PAID`, quando associado a uma contratação local válida e ainda `PENDENTE`, permite atualizar a assinatura para **`ATIVA`**, com datas de início e vencimento.
10. O Flutter, ao consultar o backend ou receber uma autorização offline válida, libera os lançamentos conforme as regras de acesso implementadas.

**Importante:** criar o checkout **não** ativa o plano. A ativação depende do processamento legítimo da confirmação financeira.

### 4.1. Configuração e comunicação HTTP

O `asaas.service.ts` concentra a comunicação com a API. O método `getHeaders()` envia a credencial `ASAAS_API_KEY` no cabeçalho `access_token`, enquanto `request<T>()` realiza a requisição e interpreta as respostas de sucesso e erro. O código separa ambiente de testes (`api-sandbox.asaas.com`) do ambiente de produção.

O payload de checkout utiliza, entre outros campos, `billingTypes: ['CREDIT_CARD']`, `chargeTypes: ['RECURRENT']`, `customer`, `externalReference`, `items` e `subscription.cycle`. O serviço converte períodos do Route Cash — por exemplo, `MENSAL` → `MONTHLY` e `TRIMESTRAL` → `QUARTERLY` — para os ciclos aceitos pelo gateway.

## 5. Webhooks: como a automatização funciona

### 5.1. Recebimento seguro e persistência

O serviço `webhooks.service.ts` expõe a rotina `receberEventoAsaas()`. Antes de aceitar uma mensagem, ele:

1. Valida o token enviado pelo Asaas, usando comparação com `timingSafeEqual`.
2. Verifica se o payload apresenta identificador e tipo de evento válidos.
3. Filtra os campos necessários para persistência, sem guardar dados sensíveis de cartão no registro de webhook.
4. Tenta gravar `EventoWebhook` com situação **`PENDENTE`**, respeitando a unicidade de `id_evento`.
5. Retorna confirmação de recebimento **somente após a gravação bem-sucedida no PostgreSQL**.

Com isso, uma resposta **HTTP 200** indica que a entrega foi aceita e registrada, **não necessariamente que a regra financeira já terminou de executar**.

### 5.2. Processamento independente do recebimento

O serviço inicia um processador periódico (polling, no código analisado, a cada **5 segundos**). Ele identifica eventos elegíveis e executa `processarArmazenado()`:

- Faz uma marcação condicional de processamento, evitando que dois executores assumam simultaneamente o mesmo evento.
- Executa a regra financeira e a marcação de sucesso **dentro de uma transação Prisma**.
- Em sucesso, altera a situação para **`PROCESSADO`**.
- Em falhas transitórias, mantém o evento para **nova tentativa** com atraso progressivo.
- Em inconsistências de vínculo ou após atingir o limite de tentativas, encaminha para **`RECONCILIACAO`**, preservando as informações para diagnóstico.

A persistência do evento antes da resposta ao Asaas evita perder sua trilha de auditoria quando há falha de associação. A transação entre a operação financeira e a marcação de processamento reduz o risco de uma atualização parcial.

### 5.3. Eventos de negócio implementados

| Evento | Função no Route Cash |
|---|---|
| `CHECKOUT_PAID` | Ativa assinatura local `PENDENTE` vinculada ao checkout legítimo |
| `SUBSCRIPTION_CREATED` | Associa o `asaas_subscription_id` ao registro interno correto |
| `PAYMENT_CREATED` | Registra nova cobrança vinculada à assinatura, inicialmente `PENDENTE` quando aplicável |
| `PAYMENT_CONFIRMED` / `PAYMENT_RECEIVED` | Confirma cobrança, define `PAGO` e tenta renovar a vigência |
| `PAYMENT_OVERDUE` | Registra cobrança vencida e suspende assinatura apenas sob as condições previstas na regra de negócio |
| `SUBSCRIPTION_DELETED` | Atualiza a assinatura local para `CANCELADA` e registra a data de cancelamento |
| `PAYMENT_DELETED` | Cancela cobranças elegíveis ainda não pagas, preservando as que já estão `PAGO` |

O dispatcher (`processarEvento()`) também contempla a chegada de `PAYMENT_CONFIRMED` **antes** de `PAYMENT_CREATED`: se a cobrança ainda não estiver registrada, tenta criá-la com as verificações necessárias e, depois, processar a confirmação. Uma cobrança sem associação confiável **não deve liberar acesso a outra conta**.

## 6. Renovação recorrente e cálculo de vigência

Cada novo ciclo de cobrança recebe um identificador próprio (`asaas_payment_id`). A confirmação do pagamento aciona `processarPaymentConfirmed()`, que:

1. Identifica a cobrança e valida o vínculo com assinatura recorrente e Customer.
2. Verifica se ela já está `PAGO`, retornando sem processar novamente nesse caso.
3. Atualiza condicionalmente a cobrança elegível de `PENDENTE`/`VENCIDO` para `PAGO`.
4. Chama `renovarAssinatura()` na **mesma transação**.
5. Calcula a nova data de vencimento conforme a data do ciclo de cobrança e a periodicidade do plano.
6. Usa atualização condicional para impedir prorrogação indevida de ciclos que já foram contemplados.

Exemplo efetivamente testado em **30/11/2026**, mediante antecipação no Sandbox:

| Campo | Evidência observada |
|---|---|
| Assinatura recorrente | `sub_8ofbz1kuatbqd7yz` |
| Primeira cobrança | `pay_0_kxj4618pxtgu1a` — `CONFIRMED`, vencimento 19/11/2026 |
| Segunda cobrança | `pay_0_o0k94bi8s6p9yy` — inicialmente `PENDING`, vencimento 19/12/2026 |
| Valor da segunda cobrança | R$ 19,90 |
| Confirmação simulada | Asaas Sandbox, com webhook recebido pelo ngrok (HTTP 200) |
| Registro local | Segundo pagamento registrado como `PAGO` |
| Nova vigência observada no Prisma | **19/01/2027 (`2027-01-19T00:00:00.000Z`)** |

**Interpretação:** o segundo pagamento foi reconhecido e a validade avançou para o ciclo seguinte. Como a cobrança foi gerada e confirmada antecipadamente no Sandbox, o teste demonstra o funcionamento da regra em **renovação simulada**, e não a execução temporal automática de um mês real em produção.

## 7. Cancelamento e controle de acesso

O cancelamento definitivo da recorrência foi testado no Sandbox pelo endpoint `DELETE /subscriptions/{id}`. O Asaas enviou a notificação de exclusão, o backend processou o evento correspondente e a situação local foi atualizada para `CANCELADA`.

**Evidências do cenário testado:**

| Campo | Resultado |
|---|---|
| Usuário de teste | `daacdc21-65f5-497e-ae54-66a769fbb443` |
| Assinatura recorrente | `sub_6a5qu4hwa67h0af4` |
| Ciclo | `QUARTERLY` (trimestral) |
| Situação antes da operação | `ACTIVE` no Asaas |
| Entrega da comunicação | ngrok retornou HTTP 200 |
| Situação observada no Prisma | `CANCELADA` |
| Aplicativo Flutter, com conexão | Impediu novos lançamentos após o cancelamento |

O método `processarSubscriptionDeleted()` valida o identificador e o Customer antes de cancelar o registro correto, além de evitar executar um novo cancelamento quando o registro já está `CANCELADA`.

**Distinção relevante:** esse teste comprova que um cancelamento iniciado **no Asaas** foi refletido no Route Cash. Ele não comprova que o endpoint local `PATCH /assinaturas/atual/cancelar` encerra também uma recorrência no gateway; esse é um fluxo diferente e merece verificação própria.

## 8. Idempotência e tratamento de duplicidade

A idempotência é a propriedade de evitar efeitos repetidos ao executar novamente uma mesma operação. Na integração, ela aparece em diferentes camadas:

- **Evento:** `id_evento` único na tabela de inbox. O mesmo webhook reenviado é reconhecido como duplicado, sem criar nova entrada equivalente.
- **Cobrança:** `asaas_payment_id` identifica unicamente um pagamento. O serviço consulta a existência do registro antes de criá-lo e utiliza `upsert` para não sobrescrever uma cobrança existente.
- **Confirmação:** pagamentos já `PAGO` não são confirmados outra vez.
- **Renovação:** a data de vencimento e o ciclo de cobrança são comparados antes de estender o acesso; a atualização é condicional.
- **Ativação/cancelamento:** estados já processados não são reaplicados indiscriminadamente.

### Teste realizado em 30/11/2026

Foi reenviado via **Replay no inspetor do ngrok** o evento `PAYMENT_CONFIRMED` referente à segunda cobrança `pay_0_o0k94bi8s6p9yy`. Em seguida, a comparação visual pelo Prisma Studio indicou:

1. Resposta HTTP 200 ao evento repetido.
2. **Um único** pagamento para o identificador testado, com situação `PAGO`.
3. Assinatura permanecendo `ATIVA`.
4. Data de vencimento permanecendo em **19/01/2027**, sem avanço adicional.

**Conclusão do teste:** a repetição daquele **mesmo evento** não duplicou a cobrança nem renovou novamente a assinatura. Cenários com **eventos distintos referentes à mesma cobrança** exigiriam uma validação adicional para cobertura mais ampla.

## 9. Autorização offline no Flutter

O aplicativo utiliza uma autorização assinada digitalmente para permitir lançamentos sem conexão, dentro do prazo concedido pelo servidor.

### 9.1. Emissão pelo backend

O método `AssinaturasService.emitirAutorizacaoOffline()` exige que a assinatura seja `ATIVA`, pertença ao usuário autenticado e esteja dentro de seu período de vigência. O NestJS gera um token contendo, entre outros dados, usuário (`sub`), assinatura (`sid`), emissão (`iat`) e expiração (`exp`), e o assina com a **chave privada Ed25519**, configurada em `OFFLINE_SIGNING_PRIVATE_KEY_B64`.

A autorização tem validade **máxima de sete dias**, limitada também ao fim do período pago. Ela não autoriza ultrapassar o vencimento da assinatura.

### 9.2. Verificação pelo aplicativo

O serviço Flutter `offline_authorization_service.dart`:

- Solicita uma nova autorização ao endpoint `GET /assinaturas/autorizacao-offline` quando há conexão.
- Confere formato, identidade do usuário, datas e assinatura digital com **chave pública Ed25519**.
- Guarda o token válido em armazenamento seguro para uso offline.
- Preserva uma autorização anteriormente válida em caso de indisponibilidade transitória de rede, respeitando sua expiração.
- Remove a concessão local diante de negativas explícitas de autenticação/autorização (`401`/`403`) durante a renovação.

### 9.3. Falha diagnosticada e corrigida em 26/11/2026

O backend emitia a autorização corretamente, mas o Flutter bloqueava ganhos. Os logs identificaram:

```text
[OFFLINE AUTH] Chave pública configurada: false
[OFFLINE AUTH] Token recebido. Assinatura válida: false
```

A causa foi uma compilação do Flutter **sem** a variável `OFFLINE_PUBLIC_KEY_B64` definida por `--dart-define`. Depois de recompilar o aplicativo com a **chave pública correspondente à chave privada do backend**, a verificação voltou a funcionar e os lançamentos foram liberados.

Esse incidente demonstrou a importância de documentar as configurações de compilação: `String.fromEnvironment()` é resolvido durante a compilação, e um novo `flutter run` sem a variável pode gerar uma instalação incapaz de validar os tokens. **A chave privada jamais deve ser incluída no aplicativo.**

### 9.4. Limite conhecido do cancelamento offline

Um dispositivo totalmente desconectado não recebe imediatamente o aviso de cancelamento feito no servidor. Se possuir uma autorização criptograficamente válida emitida antes do cancelamento, poderá continuar aceitando lançamentos locais **até o prazo da autorização**, conforme a implementação. Na reconexão, deverá consultar o servidor e aplicar a nova situação.

O cancelamento **online** com bloqueio de novos ganhos foi testado. O cenário específico de **cancelar depois de deixar o celular totalmente offline, antes de sua reconexão**, ainda não foi validado de ponta a ponta.

## 10. Histórico das correções da integração

### 10.1. Problema original observado em 25/11/2026

Um `PAYMENT_CONFIRMED` inicialmente gerou erro `404` devido à ausência de cobrança correspondente no banco. Também foram identificados eventos externos antigos relativos a checkout e Customer sem vínculo recuperável na base local. A sequência de erros de entrega contribuiu para atrasos no envio de webhooks pelo Asaas.

### 10.2. Solução implementada

- Separação entre recebimento persistente e processamento financeiro dos eventos.
- Inbox de webhooks com estados de processamento e reprocessamento controlado.
- Reconciliação para eventos cujo vínculo local é inconsistente ou inexistente.
- Tratamento de confirmações que chegam antes do registro da cobrança, preservando validações de identidade.
- Idempotência baseada em identificadores externos e transações de banco.
- Retomada da entrega de webhooks do Asaas no Sandbox após a regularização do fluxo, incluindo remoção do *backoff* observado no ambiente de testes.

**Cuidado:** um evento órfão deve ser investigado, não utilizado para associar arbitrariamente pagamentos a outro usuário.

## 11. Matriz consolidada de testes

| Cenário | Evidência principal | Situação |
|---|---|---|
| Criação do Customer/checkout recorrente | Checkout criado e usado para contratação | **Validado no Sandbox** |
| Confirmação inicial e ativação | Pagamento reconhecido, assinatura `ATIVA` | **Validado no Sandbox** |
| `PAYMENT_CREATED`/`PAYMENT_CONFIRMED` | Cobranças persistidas e alteradas para `PAGO` | **Validado no Sandbox** |
| Nova cobrança recorrente | Segunda cobrança criada para o mesmo `subscription_id` | **Validado no Sandbox** |
| Renovação antecipada | Vencimento atualizado para 19/01/2027 | **Validado no Sandbox** |
| Cancelamento definitivo no gateway | Webhook recebido, assinatura `CANCELADA` | **Validado no Sandbox** |
| Bloqueio de lançamento após cancelamento online | Flutter impediu novo ganho | **Validado** |
| Repetição do mesmo webhook | Sem novo pagamento e sem prorrogação adicional | **Validado no cenário testado** |
| Emissão e validação Ed25519 | Backend emitiu; Flutter validou após recompilação correta | **Validado** |
| Evento sem vínculo local | Persistência e classificação para reconciliação | **Validado nos testes de diagnóstico** |
| Renovação no transcorrer natural de um mês | Sem simulação de antecipação | **Pendente** |
| Cancelamento remoto com celular já desconectado | Avaliar autorização local prévia e reconexão | **Pendente** |
| Suspensão e reativação completas no aplicativo | Validação ponta a ponta e política de acesso | **Parcial / pendente de cobertura** |
| Falha de cobrança em produção | Tratamento integral e observabilidade | **Pendente** |
| Cancelamento iniciado pelo endpoint interno com reflexo no gateway | Verificar se também encerra recorrência externa | **Pendente** |

## 12. Principais arquivos e métodos para apresentação

| Arquivo | Método / elemento | O que demonstra |
|---|---|---|
| `backend/src/asaas/asaas.service.ts` | `obterOuCriarCliente()` | Cadastro e reutilização de Customer |
| `backend/src/asaas/asaas.service.ts` | `criarCheckoutAssinatura()` | Criação do checkout de cobrança recorrente |
| `backend/src/assinaturas/assinaturas.service.ts` | `contratarComAsaas()` | Contratação local `PENDENTE` e vínculo com gateway |
| `backend/src/webhooks/webhooks.service.ts` | `receberEventoAsaas()` | Autenticação, persistência e reconhecimento de duplicidades |
| `backend/src/webhooks/webhooks.service.ts` | `processarEvento()` | Encaminhamento aos handlers dos eventos |
| `backend/src/webhooks/webhooks.service.ts` | `processarPaymentConfirmed()` | Marcação do pagamento como `PAGO` |
| `backend/src/webhooks/webhooks.service.ts` | `renovarAssinatura()` | Cálculo e atualização condicional do vencimento |
| `backend/src/webhooks/webhooks.service.ts` | `processarSubscriptionDeleted()` | Reflexo local do cancelamento no Asaas |
| `backend/src/webhooks/webhooks.service.ts` | `processarLote()` / `processarArmazenado()` | Inbox durável, tentativas, transações e reconciliação |
| `backend/src/assinaturas/assinaturas.service.ts` | `emitirAutorizacaoOffline()` | Assinatura digital Ed25519 pelo backend |
| `backend/src/common/guards/assinatura-ativa.guard.ts` | `canActivate()` | Impedimento de ações protegidas sem assinatura vigente |
| Serviço Flutter de autorização offline | `_verificarToken()` / `autorizarEscrita()` | Verificação da assinatura e autorização local |

## 13. Conclusão

A integração Asaas do Route Cash atingiu o objetivo funcional de automatizar, no **ambiente Sandbox**, a contratação, a ativação, o registro de cobranças, a renovação antecipada e o cancelamento de assinaturas, com reflexo nos dados do PostgreSQL e na liberação de funcionalidades do aplicativo.

A principal evolução técnica foi a adoção de **recebimento persistente e processamento independente dos webhooks**, combinados com validação de vínculos, transações Prisma e idempotência. Essas medidas permitiram recuperar a entrega de eventos e impedir que notificações repetidas ou sem associação válida gerassem atualizações financeiras indevidas.

O teste de renovação confirmou o registro de uma segunda cobrança `PAGO` e a extensão da vigência para **19/01/2027**. O teste de cancelamento confirmou o recebimento do evento externo, a mudança local para `CANCELADA` e o bloqueio de novos lançamentos com o aplicativo conectado. O Replay do mesmo webhook confirmou ausência de duplicação financeira no cenário testado.

Por fim, a correção da compilação do Flutter com a chave pública Ed25519 restabeleceu a verificação da autorização offline. O mecanismo permite continuar operando durante uma indisponibilidade temporária de conexão sem confiar em um simples indicador local de assinatura ativa.

**Conclusão formal:** os fluxos principais foram **implementados e validados em desenvolvimento/Sandbox**, com evidências concretas de funcionamento. Os cenários ainda não testados ou dependentes de políticas adicionais encontram-se expressamente indicados neste documento; não se afirma uma homologação integral em produção.

---

**Nicollas Pilatti**  
*Route Cash — Registro técnico de desenvolvimento e testes*  
**30 de novembro de 2026**

# Relatório técnico de implementação e validação — Integração Asaas e autorização de assinaturas no Route Cash

**Projeto:** Route Cash — Sistema de gestão financeira para motoristas de aplicativo  
**Responsável pelo registro técnico:** Nicollas Pilatti  
**Data do relatório:** 26 de novembro de 2026  
**Período abordado:** 25 e 26 de novembro de 2026  
**Ambiente de validação:** Desenvolvimento local, PostgreSQL em Docker, NestJS, Flutter em dispositivo físico e Asaas Sandbox.

---

## 1. Objetivo

Este relatório documenta os trabalhos de diagnóstico, correção e validação do fluxo de contratação de planos e ativação automática de assinaturas do Route Cash pelo **Asaas**, realizados principalmente em **25/11/2026**, e a correção complementar do bloqueio de lançamentos no aplicativo Flutter em **26/11/2026**.

O objetivo funcional é garantir que, após a confirmação legítima de pagamento no Asaas, a assinatura correspondente seja identificada e atualizada no banco do Route Cash, liberando o acesso às funcionalidades protegidas. O sistema também deve receber eventos duplicados ou fora de ordem sem duplicar pagamentos e preservar para reconciliação os eventos cuja identidade não corresponda à base local.

## 2. Contexto e arquitetura

O Route Cash utiliza os seguintes componentes:

| Componente | Tecnologia | Responsabilidade neste fluxo |
|---|---|---|
| Backend | Node.js / NestJS | Criar contratação, consultar assinaturas, validar autenticação e processar webhooks |
| Persistência | PostgreSQL / Prisma ORM | Armazenar usuários, planos, assinaturas, pagamentos e eventos Asaas |
| Ambiente de banco | Docker / PostgreSQL 16 | Servir o banco `routecash` (porta do Windows `5454`, porta interna `5432`) |
| Gateway de pagamento | Asaas Sandbox | Criar checkout recorrente, manter cliente e assinatura externa, confirmar cobranças e enviar eventos |
| Exposição de webhook | ngrok | Encaminhar requisições externas para `localhost:3000/webhooks/asaas` |
| Aplicativo | Flutter / Dart | Consultar situação da assinatura e habilitar lançamentos, inclusive com autorização offline assinada |

A integração usa dois identificadores de assinatura diferentes: `Assinatura.id_assinatura` (UUID interno do Route Cash) e `asaas_subscription_id` (ID externo da assinatura recorrente). Outros campos fundamentais são `Usuario.asaas_customer_id`, `Assinatura.asaas_checkout_id` e `Pagamento.asaas_payment_id`.

## 3. Fluxo esperado de contratação e ativação

1. O usuário autenticado seleciona um plano no Route Cash.
2. O backend verifica se existe uma contratação em aberto e identifica/cria um **Customer** no Asaas.
3. O Route Cash registra uma assinatura local com `origem = ASAAS` e `situacao = PENDENTE`, inicialmente sem datas de vigência.
4. O serviço Asaas cria um checkout recorrente. Seu payload inclui `customer` e tenta enviar `externalReference` com o UUID da assinatura local.
5. O backend registra o `asaas_checkout_id` e retorna a URL do checkout para o frontend.
6. Após o pagamento no Sandbox, o Asaas envia webhooks, incluindo `CHECKOUT_PAID`, `SUBSCRIPTION_CREATED`, `PAYMENT_CREATED` e `PAYMENT_CONFIRMED` (a ordem de chegada não deve ser presumida).
7. O processamento valida os identificadores de Customer, checkout e assinatura, registra a cobrança e a confirmação e ativa a assinatura que corresponda à contratação efetivamente paga.
8. O Flutter consulta a situação da assinatura e, para operações offline, verifica um token de autorização digitalmente assinado pelo backend.

**Regra de segurança:** confirmação de pagamento não deve ativar qualquer assinatura indiscriminadamente. A vinculação ao usuário e à contratação correta é obrigatória.

## 4. Problemas identificados em 25/11/2026

### 4.1. Pagamento confirmado no Asaas, mas assinatura não ativada no Route Cash

A primeira falha relatada foi uma cobrança de **R$ 19,90**, com status `CONFIRMED` no Asaas, sem registro correspondente como pagamento local e sem ativação automática da assinatura esperada. O evento `PAYMENT_CONFIRMED` retornou inicialmente `404 Not Found`, com a mensagem **“Pagamento Asaas não encontrado.”**

O fluxo anterior dependia de o `PAYMENT_CREATED` já ter sido processado e armazenado para conseguir confirmar o pagamento. Isso tornava o processamento vulnerável à entrega fora de ordem ou à falha anterior de outro evento.

Foi examinada uma lógica de recuperação em que, ao receber uma confirmação de pagamento ainda inexistente, o serviço tenta registrá-lo a partir do payload completo antes de confirmá-lo, respeitando as verificações de vínculo. Essa medida **não** substitui a validação de assinatura e Customer.

### 4.2. Evento antigo referente a registro inexistente na base atual

O diagnóstico identificou uma contratação externa cujo checkout, assinatura recorrente e usuário original **não estavam presentes no PostgreSQL atual**. As consultas à API do Asaas confirmaram que a assinatura recorrente estava `ACTIVE`, criada em **25/11/2026**, com próxima cobrança prevista para **25/12/2026**, e que o Customer possuía uma `externalReference` com UUID de usuário. A consulta desse UUID pelo Prisma retornou `null`.

Isso mostrou que havia uma **cobrança externa real no Sandbox sem vínculo local recuperável automaticamente**. Não foi comprovada a causa histórica exata da ausência do usuário — por exemplo, exclusão, reset de dados ou uso de outra base —, portanto nenhuma dessas hipóteses foi tratada como fato confirmado.

Uma assinatura externa `ACTIVE` **não é, por si só, autorização para vincular a cobrança a outra conta do Route Cash**.

### 4.3. Tentativas de entrega com erros HTTP

Ao longo do diagnóstico, ocorreram respostas diferentes:

- **HTTP 404:** o NestJS recebeu o webhook, mas o processamento não localizou o pagamento/assinatura vinculada.
- **HTTP 502 / `ERR_NGROK_8012`:** o ngrok recebeu a chamada, mas não conseguiu estabelecer conexão com o NestJS em `localhost:3000` naquele momento.
- **HTTP 401 em requisição manual sem token:** resultado esperado, que demonstrou o funcionamento da rota e da autenticação do webhook. A mesma verificação foi feita pela URL pública do ngrok.

As diferenças são importantes: o 502 indicava indisponibilidade temporária do serviço local; o 404 indicava uma falha de associação de dados após a requisição atingir o backend.

### 4.4. Penalização da fila de webhooks

As falhas de entrega geraram penalização de eventos no Asaas. Como os eventos problemáticos continuavam recebendo respostas de erro, podiam atrasar o processamento de eventos subsequentes da fila. A configuração do webhook foi posteriormente conferida pela API, com `enabled = true` e `interrupted = false`.

## 5. Alterações realizadas na integração Asaas

### 5.1. Reestruturação do recebimento de webhooks

Foi aplicada uma alteração estrutural no recebimento dos eventos. O fluxo passou a distinguir **recebimento persistente** de **processamento das regras financeiras**:

```text
Asaas -> POST /webhooks/asaas
      -> validação de token e payload
      -> persistência do evento no PostgreSQL
      -> HTTP 200 após recebimento seguro
      -> processamento e classificação do evento
             |-> PROCESSADO: regra aplicada com sucesso
             |-> PENDENTE: aguardando processamento
             `-> RECONCILIACAO: vínculo ausente ou falha a investigar
```

Com isso, um evento de checkout inexistente não precisa mais resultar em falha contínua de entrega ao Asaas. Ele pode ser preservado para análise posterior, enquanto as demais mensagens continuam a chegar. O HTTP 200 confirma o **recebimento e armazenamento**, não necessariamente a conclusão do processamento financeiro.

A implementação foi acompanhada por alterações no `webhooks.service.ts`, na estrutura Prisma de `EventoWebhook` e por migration SQL. Foram disponibilizados scripts auxiliares na pasta `backend/scripts` para inspeção e reprocessamento controlado:

- `inspecionar-webhooks.cjs`: consulta os eventos e seus estados;
- `reprocessar-webhook.cjs`: permite novo processamento de um evento depois da correção de seu vínculo, sem presumir que todo evento órfão deva ser ativado.

A validação ocorreu no ambiente de desenvolvimento; testes de resiliência mais amplos e implantação em produção não fazem parte dos resultados confirmados neste relatório.

### 5.2. Preservação das validações financeiras

Foram mantidas as restrições de segurança de negócio: confirmação vinculada a assinatura e Customer corretos, processamento idempotente por ID do evento e prevenção de alterações duplicadas. Eventos referentes a usuários/assinaturas ausentes devem permanecer em `RECONCILIACAO`, e **não** provocar a ativação de uma assinatura diferente.

### 5.3. Inspeção dos modelos Prisma e atualização dos tipos

O `schema.prisma` foi revisado. Os campos utilizados pela integração estavam definidos com unicidade quando cabível, entre eles `asaas_customer_id`, `asaas_checkout_id`, `asaas_subscription_id` e `asaas_payment_id`.

O VS Code apresentou erros de tipos incompatíveis com o schema corrente (por exemplo, ausência aparente de `OrigemAssinatura`, `PENDENTE` e campos do Asaas). Foi realizada a atualização do Prisma Client e o editor foi reiniciado/atualizado. Posteriormente, **`npm run build` concluiu sem erros**, confirmando a compilação do backend naquele estágio. Não foi necessário apagar o banco para resolver esses diagnósticos.

### 5.4. Reestabelecimento da comunicação e remoção da penalização

Foram mantidos o NestJS na porta local 3000 e o ngrok expondo a rota `/webhooks/asaas`. Testes manuais sem o token retornaram `401 Unauthorized`, confirmando o acesso e a validação de autenticação.

A consulta da configuração do webhook via API do Asaas mostrou que ele estava habilitado e não interrompido. A chamada à operação de remoção de penalização (`removeBackoff`) retornou **HTTP 204**, confirmando a execução bem-sucedida da operação. Após isso, o painel do ngrok passou a mostrar várias requisições `POST /webhooks/asaas` com **HTTP 200**, incluindo `CHECKOUT_PAID`.

## 6. Resultados de validação no banco e nos webhooks

A inspeção inicial do histórico retornou **54 eventos `PROCESSADO`**. Após a retomada das entregas, quatro eventos ligados à contratação antiga sem vínculo foram identificados como **`RECONCILIACAO`**:

| Evento | Situação observada | Motivo |
|---|---|---|
| `CHECKOUT_PAID` | `RECONCILIACAO` | Checkout não localizado na assinatura local |
| `SUBSCRIPTION_CREATED` | `RECONCILIACAO` | Assinatura interna não encontrada |
| `PAYMENT_CREATED` | `RECONCILIACAO` | Cobrança não pôde ser associada a uma assinatura local |
| `PAYMENT_CONFIRMED` | `RECONCILIACAO` | Cobrança sem assinatura correspondente na base |

Esses eventos **não foram descartados** e não devem ser vinculados arbitrariamente a outros usuários.

Na sequência, foi confirmado pelo Prisma Studio que **assinaturas legítimas passaram para `ATIVA`** e que os **pagamentos associados passaram para `PAGO`**, com o backend e a fila de webhooks funcionando. Isso validou o núcleo do objetivo: recebimento automático, processamento e atualização do acesso sem edição manual de registros para as contratações correspondentes.

**Limite da validação:** a renovação mensal futura, estorno, cancelamento sincronizado com o gateway, falhas prolongadas de rede e um novo teste integral de cadastro até pagamento ainda exigem testes específicos.

## 7. Problema adicional em 26/11/2026 — bloqueio de lançamentos no Flutter

### 7.1. Sintoma

Mesmo com o backend ligado e uma assinatura exibida como `ATIVA`, o Flutter impedia o cadastro de ganhos, informando que era necessária uma assinatura. O AutoSync continuava sincronizando normalmente.

O usuário afetado possuía uma assinatura com período de **19/11/2026 a 30/11/2026**, ainda vigente em 26/11/2026.

### 7.2. Diagnóstico no backend

Foram incluídos logs temporários no `assinaturas.service.ts` para identificar a solicitação e a consulta de elegibilidade. Os resultados mostraram:

- Usuário autenticado reconhecido corretamente;
- Assinatura encontrada com `situacao = ATIVA` e `origem = ASAAS`;
- Vigência válida e `elegivel = true`;
- **Autorização offline emitida com sucesso**, com expiração limitada ao fim do dia 30/11/2026.

Isso demonstrou que a consulta da assinatura e a assinatura criptográfica do token estavam sendo executadas pelo backend. O bloqueio não era explicado por ausência de pagamento nem por falha de elegibilidade no servidor.

### 7.3. Diagnóstico no Flutter

No arquivo `offline_authorization_service.dart`, o app obtém a chave pública de verificação Ed25519 por:

```dart
static const String _publicKeySpkiB64 = String.fromEnvironment(
  'OFFLINE_PUBLIC_KEY_B64',
  defaultValue: '',
);
```

Foram adicionados logs temporários para verificar a configuração e a aceitação do token. O aplicativo informou:

```text
[OFFLINE AUTH] Chave pública configurada: false
[OFFLINE AUTH] Token recebido. Assinatura válida: false
```

**Causa confirmada:** o Flutter havia sido iniciado/compilado sem o parâmetro `OFFLINE_PUBLIC_KEY_B64`. Como o método de validação exige a chave pública para verificar a assinatura digital do token, retornava `false` e bloqueava os lançamentos, inclusive quando o backend estava disponível.

### 7.4. Correção aplicada e resultado

Foi recuperada, a partir da chave privada do backend, a **chave pública correspondente** em formato **SPKI/DER codificado em Base64**, sem incorporar nem expor a chave privada no aplicativo. O Flutter foi recompilado fornecendo a chave pública por `--dart-define`:

```powershell
flutter run --dart-define="OFFLINE_PUBLIC_KEY_B64=$chavePublica"
```

O usuário confirmou que **o lançamento voltou a funcionar** após a recompilação. Assim, o problema de acesso no mobile foi solucionado sem retirar o mecanismo de verificação Ed25519, sem alterar as permissões de assinatura no banco e sem comprometer o fluxo local-first.

**Observação operacional:** `String.fromEnvironment` é definido na compilação. Executar `flutter run` sem o parâmetro em uma nova compilação pode reproduzir o erro. Recomenda-se registrar o parâmetro na configuração de execução do projeto/CI, protegendo a chave privada e incluindo apenas a chave pública no app.

## 8. Testes e evidências consolidadas

| Item testado | Evidência observada | Resultado |
|---|---|---|
| Compilação do NestJS | `npm run build` sem erros | **Aprovado** |
| Consulta de assinatura no backend | Situação `ATIVA`, vigência e usuário corretos | **Aprovado** |
| Comunicação pela rota local | Requisição sem token: HTTP 401 esperado | **Aprovado** |
| Comunicação pela URL pública | Requisição sem token: HTTP 401 esperado | **Aprovado** |
| Remoção de penalização no Asaas | API retornou HTTP 204 | **Aprovado** |
| Entrega dos webhooks após correção | Ngrok mostrou requisições HTTP 200 | **Aprovado** |
| Tratamento de eventos órfãos | Quatro eventos em `RECONCILIACAO` | **Aprovado no cenário observado** |
| Ativação e pagamento | Prisma exibiu assinatura `ATIVA` e pagamento `PAGO` | **Aprovado no cenário observado** |
| Emissão da autorização offline | Log do backend mostrou concessão válida | **Aprovado** |
| Validação no Flutter sem chave pública | Resultado `false`, bloqueio reproduzido | **Causa identificada** |
| Recompilação do Flutter com chave pública | Lançamentos liberados segundo confirmação do teste | **Corrigido** |
| Renovação mensal automática | Não houve validação completa da próxima cobrança | **Pendente** |
| Cancelamento da assinatura no Asaas | Não foi validado fluxo completo de cancelamento externo | **Pendente** |
| Novo cadastro → contratação → pagamento → mobile | Foi planejado, sem evidência de execução completa neste ciclo | **Pendente como E2E independente** |

## 9. Cuidados técnicos e recomendações

1. **Não desabilitar os guards de assinatura nem a verificação Ed25519.** A correção do Flutter foi fornecer a chave pública correta, não remover a segurança.
2. **Manter a separação entre recebimento e processamento do webhook.** O HTTP 200 só deve ser enviado quando o evento tiver sido validado e persistido com sucesso, conforme a implementação adotada.
3. **Acompanhar `RECONCILIACAO`.** Eventos de contas ausentes não devem desaparecer silenciosamente nem ser associados a assinaturas de outros usuários. O reprocessamento deve ser controlado e auditável.
4. **Preservar idempotência e rastreabilidade.** O mesmo evento ou cobrança não deve gerar duplicações quando o Asaas reenviar mensagens.
5. **Garantir a configuração de build do Flutter.** Documentar `OFFLINE_PUBLIC_KEY_B64` para desenvolvimento, testes e pipeline de distribuição; nunca transportar a chave privada para o app.
6. **Remover logs de diagnóstico após a estabilização.** Logs contendo IDs de usuário e assinatura devem ser temporários, com políticas de retenção adequadas.
7. **Avaliar rotação de credenciais expostas durante testes.** Manter `ASAAS_API_KEY`, `ASAAS_WEBHOOK_TOKEN` e a chave privada de assinatura somente em variáveis de ambiente seguras.
8. **Validar a solução em ambientes isolados antes da produção.** Os resultados deste documento foram obtidos no Sandbox e em ambiente local.

## 10. Próximos passos

- Executar um teste E2E independente com **novo usuário**, contratação e pagamento em checkout novo, conferindo vínculo de Customer, checkout, assinatura e pagamento.
- Validar a **renovação mensal** (novos pagamentos, datas de vencimento e não duplicação dos ciclos).
- Implementar/validar o **cancelamento no Asaas** junto à mudança local para `CANCELADA`, evitando cobranças recorrentes indevidas.
- Validar operações de **Ganhos, Despesas e Jornadas** com assinatura ativa e durante a janela offline.
- Consolidar testes automatizados para eventos fora de ordem, duplicados, inválidos e sem correspondência local.
- Definir procedimento operacional de monitoramento e reconciliação dos eventos pendentes.

## 11. Conclusão

Os trabalhos de **25 e 26 de novembro de 2026** solucionaram dois problemas relacionados, mas distintos: a **entrega/processamento de webhooks do Asaas** e a **validação da autorização no Flutter**.

Na integração financeira, o fluxo passou a receber eventos com sucesso, preservar os casos sem vínculo para reconciliação e atualizar assinaturas correspondentes para **`ATIVA`** e pagamentos para **`PAGO`**, conforme verificado no banco. No aplicativo, o bloqueio de lançamentos foi rastreado à ausência da **chave pública Ed25519 na compilação**, solucionada com a recompilação correta.

Assim, a **ativação automática validada no Sandbox** e o **acesso às funcionalidades no Flutter** voltaram a operar nos cenários testados. Permanecem em aberto os testes de renovação recorrente, cancelamento externo e um novo ciclo E2E completo antes de considerar o fluxo apto para produção.

---

**Elaborado por:** Nicollas Pilatti  
**Data:** 26/11/2026  
**Projeto:** Route Cash

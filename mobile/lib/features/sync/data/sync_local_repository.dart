import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../../core/database/app_database.dart';
import '../../../core/database/database_tables.dart';
import 'sync_outbox_item.dart';
import 'sync_snapshot.dart';

// BANCA 01 — Repositório local da sincronização. Centraliza o acesso ao SQLite,
// a fila de operações pendentes (outbox) e a aplicação do snapshot do servidor.
// Não faz requisições HTTP: isso fica a cargo do SyncManager e seus serviços.
class SyncLocalRepository {
  final AppDatabase _appDatabase;

  SyncLocalRepository({AppDatabase? appDatabase})
    : _appDatabase = appDatabase ?? AppDatabase.instance;

  Future<Database> get _db => _appDatabase.database;

  // ------------------------------------------------------------
  // OUTBOX
  // ------------------------------------------------------------

  // BANCA 02 — Registra um 'upsert' (criar ou atualizar) na outbox.
  // O payload é serializado como JSON para envio em uma sincronização futura.
  Future<void> enqueueUpsert({
    required String entidade,
    required String registroId,
    required Map<String, dynamic> payload,
    DateTime? atualizadoEm,
  }) async {
    await _upsertOutbox(
      entidade: entidade,
      registroId: registroId,
      operacao: 'upsert',
      payloadJson: jsonEncode(payload),
      atualizadoEm: atualizadoEm ?? DateTime.now(),
    );
  }

  // BANCA 03 — Registra a exclusão lógica de sincronização na outbox.
  // A operação é 'delete' e não precisa enviar o payload completo.
  Future<void> enqueueDelete({
    required String entidade,
    required String registroId,
    DateTime? atualizadoEm,
  }) async {
    await _upsertOutbox(
      entidade: entidade,
      registroId: registroId,
      operacao: 'delete',
      payloadJson: null,
      atualizadoEm: atualizadoEm ?? DateTime.now(),
    );
  }

  // BANCA 04 — Mantém uma operação por combinação entidade + registroId.
  // Se ela já existir, substitui a operação e reinicia o estado para 'pendente'.
  // A transação evita atualização parcial da entrada da outbox.
  Future<void> _upsertOutbox({
    required String entidade,
    required String registroId,
    required String operacao,
    required String? payloadJson,
    required DateTime atualizadoEm,
  }) async {
    final db = await _db;

    await db.transaction((txn) async {
      final existing = await txn.query(
        DatabaseTables.syncOutbox,
        columns: ['id'],
        where: 'entidade = ? AND registro_id = ?',
        whereArgs: [entidade, registroId],
        limit: 1,
      );

      final values = <String, Object?>{
        'entidade': entidade,
        'registro_id': registroId,
        'operacao': operacao,
        'payload_json': payloadJson,
        'estado': 'pendente',
        'codigo_erro': null,
        'motivo_erro': null,
        'tentativas': 0,
        'atualizado_em': atualizadoEm.toUtc().toIso8601String(),
      };

      if (existing.isEmpty) {
        await txn.insert(DatabaseTables.syncOutbox, values);
      } else {
        await txn.update(
          DatabaseTables.syncOutbox,
          values,
          where: 'entidade = ? AND registro_id = ?',
          whereArgs: [entidade, registroId],
        );
      }
    });
  }

  // BANCA 05 — Busca até 200 operações pendentes, das mais antigas às novas.
  // O gerenciador de sincronização pode enviá-las em lotes.
  Future<List<SyncOutboxItem>> findPending({int limit = 200}) async {
    final db = await _db;

    final rows = await db.query(
      DatabaseTables.syncOutbox,
      where: 'estado = ?',
      whereArgs: ['pendente'],
      orderBy: 'atualizado_em ASC',
      limit: limit,
    );

    return rows.map(SyncOutboxItem.fromMap).toList();
  }

  // BANCA 06 — Busca entradas sinalizadas como 'atencao', que precisam
  // de resolução antes de serem reenviadas.
  Future<List<SyncOutboxItem>> findNeedsAttention() async {
    final db = await _db;

    final rows = await db.query(
      DatabaseTables.syncOutbox,
      where: 'estado = ?',
      whereArgs: ['atencao'],
      orderBy: 'atualizado_em DESC',
    );

    return rows.map(SyncOutboxItem.fromMap).toList();
  }

  // BANCA 07 — Indica se há ALGUMA entrada na outbox para o registro.
  // Atenção: neste método, não há filtro por estado='pendente';
  // ele também retorna true se a entrada estiver em 'atencao'.
  Future<bool> hasPending({
    required String entidade,
    required String registroId,
  }) async {
    final db = await _db;

    final result = await db.query(
      DatabaseTables.syncOutbox,
      columns: ['id'],
      where: 'entidade = ? AND registro_id = ?',
      whereArgs: [entidade, registroId],
      limit: 1,
    );

    return result.isNotEmpty;
  }

  // BANCA 08 — Lista os IDs que ainda possuem operações na outbox,
  // incluindo entradas em atenção. Usado para proteger alterações locais.
  Future<Set<String>> pendingRecordIds({String? entidade}) async {
    final db = await _db;

    final rows = await db.query(
      DatabaseTables.syncOutbox,
      columns: ['registro_id'],
      where: entidade == null ? null : 'entidade = ?',
      whereArgs: entidade == null ? null : [entidade],
    );

    return rows.map((row) => row['registro_id'].toString()).toSet();
  }

  // BANCA 09 — Remove da outbox uma operação já resolvida/concluída
  // pelo fluxo de sincronização. Não apaga o registro de negócio.
  Future<void> removeOutbox({
    required String entidade,
    required String registroId,
  }) async {
    final db = await _db;

    await db.delete(
      DatabaseTables.syncOutbox,
      where: 'entidade = ? AND registro_id = ?',
      whereArgs: [entidade, registroId],
    );
  }

  // BANCA 10 — Marca falha que exige atenção e guarda código + motivo.
  // Útil para entender por que uma operação não foi aplicada no servidor.
  Future<void> markNeedsAttention({
    required String entidade,
    required String registroId,
    required String codigo,
    required String motivo,
  }) async {
    final db = await _db;

    await db.update(
      DatabaseTables.syncOutbox,
      {'estado': 'atencao', 'codigo_erro': codigo, 'motivo_erro': motivo},
      where: 'entidade = ? AND registro_id = ?',
      whereArgs: [entidade, registroId],
    );
  }

  // BANCA 11 — Recoloca uma entrada em 'pendente', limpando o erro
  // e zerando o contador de tentativas para permitir novo envio.
  Future<void> markPendingAgain({
    required String entidade,
    required String registroId,
  }) async {
    final db = await _db;

    await db.update(
      DatabaseTables.syncOutbox,
      {
        'estado': 'pendente',
        'codigo_erro': null,
        'motivo_erro': null,
        'tentativas': 0,
        'atualizado_em': DateTime.now().toUtc().toIso8601String(),
      },
      where: 'entidade = ? AND registro_id = ?',
      whereArgs: [entidade, registroId],
    );
  }

  // BANCA 12 — Incrementa o número de tentativas e registra uma falha interna.
  // O UPDATE SQL faz o incremento diretamente no SQLite.
  Future<void> incrementAttempts({
    required String entidade,
    required String registroId,
    String? motivoErro,
  }) async {
    final db = await _db;

    await db.rawUpdate(
      '''
      UPDATE ${DatabaseTables.syncOutbox}
      SET tentativas = tentativas + 1,
          codigo_erro = ?,
          motivo_erro = ?
      WHERE entidade = ?
        AND registro_id = ?
      ''',
      ['ERRO_INTERNO', motivoErro, entidade, registroId],
    );
  }

  // BANCA 13 — Reavalia operações em 'atencao' por dependência ausente.
  // Após receber o snapshot, verifica no cache se o veículo, plataforma
  // ou categoria agora existe. Se estiver resolvida, devolve à fila pendente.
  Future<int> requeueResolvedDependencyAttention() async {
    final db = await _db;

    return db.transaction((txn) async {
      final attentionRows = await txn.query(
        DatabaseTables.syncOutbox,
        where:
            'estado = ? '
            'AND codigo_erro = ? '
            'AND operacao = ? '
            'AND payload_json IS NOT NULL',
        whereArgs: ['atencao', 'NAO_ENCONTRADO', 'upsert'],
      );

      if (attentionRows.isEmpty) {
        return 0;
      }

      // Dependências que atualmente existem no cache local.
      // Como este método será executado DEPOIS do snapshot,
      // esses caches já representam o estado confirmado
      // pelo servidor.
      final vehicleRows = await txn.query(
        DatabaseTables.veiculosCache,
        columns: ['id_veiculo'],
        where: 'ativo = ?',
        whereArgs: [1],
      );

      final platformRows = await txn.query(
        DatabaseTables.plataformasCache,
        columns: ['id_plataforma'],
        where: 'ativa = ?',
        whereArgs: [1],
      );

      final categoryRows = await txn.query(
        DatabaseTables.categoriasCache,
        columns: ['id_categoria'],
      );

      final validVehicleIds = vehicleRows
          .map((row) => row['id_veiculo'].toString())
          .toSet();

      final validPlatformIds = platformRows
          .map((row) => row['id_plataforma'].toString())
          .toSet();

      final validCategoryIds = categoryRows
          .map((row) => row['id_categoria'].toString())
          .toSet();

      // Se a própria dependência ainda possui outbox,
      // ainda não consideramos ela resolvida.
      final outboxRows = await txn.query(
        DatabaseTables.syncOutbox,
        columns: ['entidade', 'registro_id'],
      );

      final blockedDependencies = outboxRows
          .map(
            (row) =>
                '${row['entidade']}:'
                '${row['registro_id']}',
          )
          .toSet();

      var requeued = 0;

      bool vehicleReady(String id) {
        return validVehicleIds.contains(id) &&
            !blockedDependencies.contains('veiculo:$id');
      }

      bool platformReady(String id) {
        return validPlatformIds.contains(id) &&
            !blockedDependencies.contains('plataforma:$id');
      }

      bool categoryReady(String id) {
        return validCategoryIds.contains(id);
      }

      for (final row in attentionRows) {
        final rawPayload = row['payload_json']?.toString();

        if (rawPayload == null || rawPayload.isEmpty) {
          continue;
        }

        Map<String, dynamic> payload;

        try {
          final decoded = jsonDecode(rawPayload);

          if (decoded is! Map) {
            continue;
          }

          payload = Map<String, dynamic>.from(decoded);
        } catch (_) {
          continue;
        }

        final entidade = row['entidade']?.toString();

        var resolved = false;

        switch (entidade) {
          case 'ganho':
            final idVeiculo = payload['id_veiculo']?.toString();

            final idPlataforma = payload['id_plataforma']?.toString();

            if (idVeiculo != null && idPlataforma != null) {
              resolved = vehicleReady(idVeiculo) && platformReady(idPlataforma);
            }

            break;

          case 'despesa':
            final idVeiculo = payload['id_veiculo']?.toString();

            final idCategoria = payload['id_categoria']?.toString();

            if (idVeiculo != null && idCategoria != null) {
              resolved = vehicleReady(idVeiculo) && categoryReady(idCategoria);
            }

            break;

          case 'jornada':
            final idVeiculo = payload['id_veiculo']?.toString();

            if (idVeiculo != null) {
              resolved = vehicleReady(idVeiculo);
            }

            break;
        }

        if (!resolved) {
          continue;
        }

        await txn.update(
          DatabaseTables.syncOutbox,
          {
            'estado': 'pendente',
            'codigo_erro': null,
            'motivo_erro': null,
            'tentativas': 0,
            'atualizado_em': DateTime.now().toUtc().toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [row['id']],
        );

        requeued++;
      }

      return requeued;
    });
  }

  // BANCA 14 — Conta todas as entradas da outbox, não só as pendentes.
  // Serve para acompanhamento e diagnóstico local.
  Future<int> countOutbox() async {
    final db = await _db;

    final result = await db.rawQuery('''
      SELECT COUNT(*) AS total
      FROM ${DatabaseTables.syncOutbox}
      ''');

    return Sqflite.firstIntValue(result) ?? 0;
  }

  // ------------------------------------------------------------
  // LOCAL BUSINESS DATA
  // ------------------------------------------------------------

  // BANCA 15 — Atualiza o cache local de veículos.
  // O 'replace' mantém a versão mais recente com o mesmo identificador.
  Future<void> _upsertVeiculoCacheTxn(
    DatabaseExecutor db,
    Map<String, dynamic> payload,
  ) async {
    await db.insert(DatabaseTables.veiculosCache, {
      'id_veiculo': payload['id_veiculo'].toString(),
      'marca': payload['marca']?.toString() ?? '',
      'modelo': payload['modelo']?.toString() ?? '',
      'placa': payload['placa']?.toString(),
      'ativo': _boolToInt(payload['ativo']),
      'principal': _boolToInt(payload['principal']),
      'raw_json': jsonEncode(payload),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // BANCA 16 — Mantém o cache de plataformas para consultas offline.
  Future<void> _upsertPlataformaCacheTxn(
    DatabaseExecutor db,
    Map<String, dynamic> payload,
  ) async {
    await db.insert(
      DatabaseTables.plataformasCache,
      {
        'id_plataforma': payload['id_plataforma'].toString(),
        'nome': payload['nome']?.toString() ?? '',
        'ativa': _boolToInt(payload['ativa']),
        'padrao': _boolToInt(payload['padrao']),
        'raw_json': jsonEncode(payload),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // BANCA 17 — Persiste ou atualiza um ganho na tabela local do SQLite.
  Future<void> upsertGanho(Map<String, dynamic> payload) async {
    final db = await _db;

    await _upsertGanhoTxn(db, payload);
  }

  // BANCA 18 — Remove um ganho do SQLite. O registro da operação
  // de exclusão na outbox é responsabilidade da camada chamadora.
  Future<void> deleteGanho(String idGanho) async {
    final db = await _db;

    await db.delete(
      DatabaseTables.ganhosLocal,
      where: 'id_ganho = ?',
      whereArgs: [idGanho],
    );
  }

  // BANCA 19 — Persiste ou atualiza uma despesa local.
  Future<void> upsertDespesa(Map<String, dynamic> payload) async {
    final db = await _db;

    await _upsertDespesaTxn(db, payload);
  }

  // BANCA 20 — Remove uma despesa do banco local.
  Future<void> deleteDespesa(String idDespesa) async {
    final db = await _db;

    await db.delete(
      DatabaseTables.despesasLocal,
      where: 'id_despesa = ?',
      whereArgs: [idDespesa],
    );
  }

  // BANCA 21 — Persiste ou atualiza uma jornada, inclusive offline.
  Future<void> upsertJornada(Map<String, dynamic> payload) async {
    final db = await _db;

    await _upsertJornadaTxn(db, payload);
  }

  // BANCA 22 — Remove uma jornada do SQLite; a exclusão remota
  // depende de sua correspondente operação na outbox.
  Future<void> deleteJornada(String idJornada) async {
    final db = await _db;

    await db.delete(
      DatabaseTables.jornadasLocal,
      where: 'id_jornada = ?',
      whereArgs: [idJornada],
    );
  }

  // BANCA 23 — Atualiza o cache local de veículos.
  Future<void> upsertVeiculo(Map<String, dynamic> payload) async {
    final db = await _db;

    await _upsertVeiculoCacheTxn(db, payload);
  }

  // BANCA 24 — Atualiza o cache local de plataformas.
  Future<void> upsertPlataforma(Map<String, dynamic> payload) async {
    final db = await _db;

    await _upsertPlataformaCacheTxn(db, payload);
  }

  // ------------------------------------------------------------
  // SNAPSHOT / RECONCILIATION
  // ------------------------------------------------------------

  // BANCA 25 — Reconciliação: compara o snapshot confirmado do servidor
  // com os dados no SQLite. Protege registros que ainda estão na outbox
  // para não sobrescrever alterações locais não sincronizadas.
  // Executa as etapas em uma transação, evitando estado parcialmente atualizado.
  Future<void> reconcileSnapshot(SyncSnapshot snapshot) async {
    final pendingVehicles = await pendingRecordIds(entidade: 'veiculo');

    final pendingPlatforms = await pendingRecordIds(entidade: 'plataforma');

    final pendingGains = await pendingRecordIds(entidade: 'ganho');

    final pendingExpenses = await pendingRecordIds(entidade: 'despesa');

    final pendingJourneys = await pendingRecordIds(entidade: 'jornada');

    final db = await _db;

    await db.transaction((txn) async {
      await _reconcileVehicles(txn, snapshot.veiculos, pendingVehicles);

      await _reconcilePlatforms(txn, snapshot.plataformas, pendingPlatforms);

      await _replaceCategories(txn, snapshot);

      await _reconcileGains(
        txn,
        snapshot.ganhos,
        pendingGains,
        snapshot.sincronizadoEm,
      );

      await _reconcileExpenses(
        txn,
        snapshot.despesas,
        pendingExpenses,
        snapshot.sincronizadoEm,
      );

      await _reconcileJourneys(
        txn,
        snapshot.jornadas,
        pendingJourneys,
        snapshot.sincronizadoEm,
      );
    });
  }

  // BANCA 26 — Atualiza os veículos a partir do servidor, mas preserva
  // IDs protegidos pela outbox e remove cache antigo sem pendência.
  // Também evita exibir dois veículos principais na reconciliação.
  Future<void> _reconcileVehicles(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> serverItems,
    Set<String> protectedIds,
  ) async {
    final serverIds = <String>{};

    for (final item in serverItems) {
      final id = item['id_veiculo'].toString();

      serverIds.add(id);

      if (protectedIds.contains(id)) {
        continue;
      }

      await _upsertVeiculoCacheTxn(txn, item);
    }

    final localRows = await txn.query(
      DatabaseTables.veiculosCache,
      columns: ['id_veiculo'],
    );

    for (final row in localRows) {
      final id = row['id_veiculo'].toString();

      if (!serverIds.contains(id) && !protectedIds.contains(id)) {
        await txn.delete(
          DatabaseTables.veiculosCache,
          where: 'id_veiculo = ?',
          whereArgs: [id],
        );
      }
    }

    // Se existe um principal local ainda
    // pendente, evita exibir dois principais
    // durante a reconciliação.
    final principalRows = await txn.query(
      DatabaseTables.veiculosCache,
      columns: ['id_veiculo'],
      where: 'principal = ? AND ativo = ?',
      whereArgs: [1, 1],
    );

    final protectedPrincipalIds = principalRows
        .map((row) => row['id_veiculo'].toString())
        .where(protectedIds.contains)
        .toSet();

    if (protectedPrincipalIds.isNotEmpty) {
      final placeholders = List.filled(
        protectedPrincipalIds.length,
        '?',
      ).join(',');

      await txn.rawUpdate('''
      UPDATE ${DatabaseTables.veiculosCache}
      SET principal = 0
      WHERE id_veiculo NOT IN ($placeholders)
      ''', protectedPrincipalIds.toList());
    }
  }

  // BANCA 27 — Mesma lógica de reconciliação para as plataformas.
  Future<void> _reconcilePlatforms(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> serverItems,
    Set<String> protectedIds,
  ) async {
    final serverIds = <String>{};

    for (final item in serverItems) {
      final id = item['id_plataforma'].toString();

      serverIds.add(id);

      if (protectedIds.contains(id)) {
        continue;
      }

      await _upsertPlataformaCacheTxn(txn, item);
    }

    final localRows = await txn.query(
      DatabaseTables.plataformasCache,
      columns: ['id_plataforma'],
    );

    for (final row in localRows) {
      final id = row['id_plataforma'].toString();

      if (!serverIds.contains(id) && !protectedIds.contains(id)) {
        await txn.delete(
          DatabaseTables.plataformasCache,
          where: 'id_plataforma = ?',
          whereArgs: [id],
        );
      }
    }
  }

  // BANCA 28 — As categorias são tratadas como cache substituível: a lista
  // local é apagada e recriada usando o snapshot recebido.
  Future<void> _replaceCategories(
    DatabaseExecutor txn,
    SyncSnapshot snapshot,
  ) async {
    await txn.delete(DatabaseTables.categoriasCache);

    for (final item in snapshot.categoriasDespesa) {
      await txn.insert(
        DatabaseTables.categoriasCache,
        {
          'id_categoria': item['id_categoria'].toString(),
          'nome': item['nome']?.toString() ?? '',
          'raw_json': jsonEncode(item),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  // BANCA 29 — Método auxiliar que substitui integralmente os caches.
  // Ele existe no arquivo, mas NÃO é chamado por reconcileSnapshot() aqui.
  Future<void> _replaceCaches(
    DatabaseExecutor txn,
    SyncSnapshot snapshot,
  ) async {
    await txn.delete(DatabaseTables.veiculosCache);

    await txn.delete(DatabaseTables.plataformasCache);

    await txn.delete(DatabaseTables.categoriasCache);

    for (final item in snapshot.veiculos) {
      await txn.insert(DatabaseTables.veiculosCache, {
        'id_veiculo': item['id_veiculo'].toString(),
        'marca': item['marca']?.toString() ?? '',
        'modelo': item['modelo']?.toString() ?? '',
        'placa': item['placa']?.toString(),
        'ativo': _boolToInt(item['ativo']),
        'principal': _boolToInt(item['principal']),
        'raw_json': jsonEncode(item),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }

    for (final item in snapshot.plataformas) {
      await txn.insert(
        DatabaseTables.plataformasCache,
        {
          'id_plataforma': item['id_plataforma'].toString(),
          'nome': item['nome']?.toString() ?? '',
          'ativa': _boolToInt(item['ativa']),
          'padrao': _boolToInt(item['padrao']),
          'raw_json': jsonEncode(item),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }

    for (final item in snapshot.categoriasDespesa) {
      await txn.insert(
        DatabaseTables.categoriasCache,
        {
          'id_categoria': item['id_categoria'].toString(),
          'nome': item['nome']?.toString() ?? '',
          'raw_json': jsonEncode(item),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  // BANCA 30 — Replica ganhos confirmados do servidor, exceto os que
  // possuem alteração local pendente; remove versões locais ausentes no snapshot
  // apenas quando não há operação correspondente na outbox.
  Future<void> _reconcileGains(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> serverItems,
    Set<String> protectedIds,
    DateTime fallbackUpdatedAt,
  ) async {
    final serverIds = <String>{};

    for (final item in serverItems) {
      final id = item['id_ganho'].toString();

      serverIds.add(id);

      if (protectedIds.contains(id)) {
        continue;
      }

      await _upsertGanhoTxn(txn, {
        ...item,
        'atualizado_em': _serverUpdatedAt(item, fallbackUpdatedAt),
      });
    }

    final localRows = await txn.query(
      DatabaseTables.ganhosLocal,
      columns: ['id_ganho'],
    );

    for (final row in localRows) {
      final id = row['id_ganho'].toString();

      if (!serverIds.contains(id) && !protectedIds.contains(id)) {
        await txn.delete(
          DatabaseTables.ganhosLocal,
          where: 'id_ganho = ?',
          whereArgs: [id],
        );
      }
    }
  }

  // BANCA 31 — Reconciliação das despesas com proteção de pendências.
  Future<void> _reconcileExpenses(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> serverItems,
    Set<String> protectedIds,
    DateTime fallbackUpdatedAt,
  ) async {
    final serverIds = <String>{};

    for (final item in serverItems) {
      final id = item['id_despesa'].toString();

      serverIds.add(id);

      if (protectedIds.contains(id)) {
        continue;
      }

      await _upsertDespesaTxn(txn, {
        ...item,
        'atualizado_em': _serverUpdatedAt(item, fallbackUpdatedAt),
      });
    }

    final localRows = await txn.query(
      DatabaseTables.despesasLocal,
      columns: ['id_despesa'],
    );

    for (final row in localRows) {
      final id = row['id_despesa'].toString();

      if (!serverIds.contains(id) && !protectedIds.contains(id)) {
        await txn.delete(
          DatabaseTables.despesasLocal,
          where: 'id_despesa = ?',
          whereArgs: [id],
        );
      }
    }
  }

  // BANCA 32 — Reconciliação das jornadas com proteção de pendências.
  Future<void> _reconcileJourneys(
    DatabaseExecutor txn,
    List<Map<String, dynamic>> serverItems,
    Set<String> protectedIds,
    DateTime fallbackUpdatedAt,
  ) async {
    final serverIds = <String>{};

    for (final item in serverItems) {
      final id = item['id_jornada'].toString();

      serverIds.add(id);

      if (protectedIds.contains(id)) {
        continue;
      }

      await _upsertJornadaTxn(txn, {
        ...item,
        'atualizado_em': _serverUpdatedAt(item, fallbackUpdatedAt),
      });
    }

    final localRows = await txn.query(
      DatabaseTables.jornadasLocal,
      columns: ['id_jornada'],
    );

    for (final row in localRows) {
      final id = row['id_jornada'].toString();

      if (!serverIds.contains(id) && !protectedIds.contains(id)) {
        await txn.delete(
          DatabaseTables.jornadasLocal,
          where: 'id_jornada = ?',
          whereArgs: [id],
        );
      }
    }
  }

  // BANCA 33 — Converte o payload em colunas de ganho e realiza upsert local.
  // 'ConflictAlgorithm.replace' substitui a linha com mesmo ID.
  Future<void> _upsertGanhoTxn(
    DatabaseExecutor db,
    Map<String, dynamic> payload,
  ) async {
    await db.insert(DatabaseTables.ganhosLocal, {
      'id_ganho': payload['id_ganho'].toString(),
      'id_veiculo': payload['id_veiculo'].toString(),
      'id_plataforma': payload['id_plataforma'].toString(),
      'valor': (payload['valor'] as num).toDouble(),
      'data': payload['data'].toString(),
      'observacao': payload['observacao']?.toString(),
      'atualizado_em': payload['atualizado_em'].toString(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // BANCA 34 — Grava os valores de despesa na estrutura do SQLite.
  Future<void> _upsertDespesaTxn(
    DatabaseExecutor db,
    Map<String, dynamic> payload,
  ) async {
    await db.insert(DatabaseTables.despesasLocal, {
      'id_despesa': payload['id_despesa'].toString(),
      'id_veiculo': payload['id_veiculo'].toString(),
      'id_categoria': payload['id_categoria'].toString(),
      'valor': (payload['valor'] as num).toDouble(),
      'data': payload['data'].toString(),
      'observacao': payload['observacao']?.toString(),
      'atualizado_em': payload['atualizado_em'].toString(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // BANCA 35 — Grava início, fim e quilômetros rodados da jornada.
  Future<void> _upsertJornadaTxn(
    DatabaseExecutor db,
    Map<String, dynamic> payload,
  ) async {
    await db.insert(DatabaseTables.jornadasLocal, {
      'id_jornada': payload['id_jornada'].toString(),
      'id_veiculo': payload['id_veiculo'].toString(),
      'inicio': payload['inicio'].toString(),
      'fim': payload['fim']?.toString(),
      'km_rodados': (payload['km_rodados'] as num?)?.toDouble(),
      'atualizado_em': payload['atualizado_em'].toString(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // BANCA 36 — Usa o timestamp devolvido pelo servidor; quando ele
  // não estiver presente, usa a data da sincronização como fallback.
  String _serverUpdatedAt(Map<String, dynamic> item, DateTime fallback) {
    final value = item['data_atualizacao'] ?? item['atualizado_em'];

    if (value != null) {
      return value.toString();
    }

    return fallback.toUtc().toIso8601String();
  }

  // BANCA 37 — Converte valores booleanos para 1/0, formato comum em SQLite.
  int _boolToInt(dynamic value) {
    if (value == true || value == 1 || value == 'true' || value == '1') {
      return 1;
    }

    return 0;
  }

  // BANCA 38 — Conta os registros de cada tabela local para conferência
  // e testes da consistência antes/depois da sincronização.
  Future<Map<String, int>> localCounts() async {
    final db = await _db;

    Future<int> count(String table) async {
      final result = await db.rawQuery('SELECT COUNT(*) FROM $table');

      return Sqflite.firstIntValue(result) ?? 0;
    }

    return {
      'ganhos': await count(DatabaseTables.ganhosLocal),
      'despesas': await count(DatabaseTables.despesasLocal),
      'jornadas': await count(DatabaseTables.jornadasLocal),
      'veiculos': await count(DatabaseTables.veiculosCache),
      'plataformas': await count(DatabaseTables.plataformasCache),
      'categorias': await count(DatabaseTables.categoriasCache),
      'outbox': await count(DatabaseTables.syncOutbox),
    };
  }

  // BANCA 39 — Limpa os dados locais utilizando o AppDatabase.
  // Deve ser utilizado com cuidado, por exemplo em fluxos de limpeza de sessão.
  Future<void> clearAll() {
    return _appDatabase.clearAllLocalData();
  }
}

// BANCA 01 — UUID v4: cada nova jornada recebe um identificador único
// no próprio celular, mesmo que o dispositivo esteja sem internet.
import 'package:uuid/uuid.dart';

// BANCA 02 — SQLite: acesso ao banco local e nomes das tabelas.
// Esse armazenamento é parte da arquitetura local-first.
import '../../../core/database/app_database.dart';
import '../../../core/database/database_tables.dart';
// BANCA 03 — Sincronização: o repositório local salva os registros
// e a outbox; o SyncManager tenta enviá-los ao backend.
import '../../sync/data/sync_local_repository.dart';
import '../../sync/services/sync_manager.dart';
import 'journey.dart';

// Opção de veículo mostrada ao motorista ao iniciar/editar jornadas.
class JourneyVehicleOption {
  final String idVeiculo;
  final String marca;
  final String modelo;
  final bool principal;

  const JourneyVehicleOption({
    required this.idVeiculo,
    required this.marca,
    required this.modelo,
    required this.principal,
  });

  String get nome {
    return '$marca $modelo'.trim();
  }
}

// Retorno do salvamento: jornada atualizada + indicador de pendência.
class JourneySaveResult {
  final Journey journey;
  final bool pending;

  const JourneySaveResult({required this.journey, required this.pending});
}

// BANCA 04 — Repositório: centraliza consultas, validações e gravações
// de jornadas. A tela chama estes métodos, sem manipular o SQLite.
class JourneyRepository {
  final SyncLocalRepository _localRepository;
  final SyncManager _syncManager;

  JourneyRepository({
    required SyncLocalRepository localRepository,
    required SyncManager syncManager,
  }) : _localRepository = localRepository,
       _syncManager = syncManager;

  // BANCA 05 — Lista jornadas salvas no SQLite (mais recentes primeiro).
  // LEFT JOIN adiciona marca/modelo do veículo vindos do cache local.
  Future<List<Journey>> findAll() async {
    final db = await AppDatabase.instance.database;

    final rows = await db.rawQuery('''
      SELECT
        j.id_jornada,
        j.id_veiculo,
        j.inicio,
        j.fim,
        j.km_rodados,
        j.atualizado_em,
        v.marca AS veiculo_marca,
        v.modelo AS veiculo_modelo,
        v.placa AS veiculo_placa
      FROM ${DatabaseTables.jornadasLocal} j
      LEFT JOIN ${DatabaseTables.veiculosCache} v
        ON v.id_veiculo = j.id_veiculo
      ORDER BY j.inicio DESC
      ''');

    return rows.map(_journeyFromRow).toList();
  }

  // BANCA 06 — Uma jornada em andamento tem fim = NULL.
  // Essa consulta permite impedir duas jornadas simultâneas.
  Future<Journey?> findInProgress() async {
    final db = await AppDatabase.instance.database;

    final rows = await db.rawQuery('''
      SELECT
        j.id_jornada,
        j.id_veiculo,
        j.inicio,
        j.fim,
        j.km_rodados,
        j.atualizado_em,
        v.marca AS veiculo_marca,
        v.modelo AS veiculo_modelo,
        v.placa AS veiculo_placa
      FROM ${DatabaseTables.jornadasLocal} j
      LEFT JOIN ${DatabaseTables.veiculosCache} v
        ON v.id_veiculo = j.id_veiculo
      WHERE j.fim IS NULL
      ORDER BY j.inicio DESC
      LIMIT 1
      ''');

    if (rows.isEmpty) {
      return null;
    }

    return _journeyFromRow(rows.first);
  }

  // Busca uma jornada específica pelo UUID. O '?' é parâmetro SQL,
  // evitando concatenar diretamente o ID na consulta.
  Future<Journey?> findOne(String idJornada) async {
    final db = await AppDatabase.instance.database;

    final rows = await db.rawQuery(
      '''
      SELECT
        j.id_jornada,
        j.id_veiculo,
        j.inicio,
        j.fim,
        j.km_rodados,
        j.atualizado_em,
        v.marca AS veiculo_marca,
        v.modelo AS veiculo_modelo,
        v.placa AS veiculo_placa
      FROM ${DatabaseTables.jornadasLocal} j
      LEFT JOIN ${DatabaseTables.veiculosCache} v
        ON v.id_veiculo = j.id_veiculo
      WHERE j.id_jornada = ?
      LIMIT 1
      ''',
      [idJornada],
    );

    if (rows.isEmpty) {
      return null;
    }

    return _journeyFromRow(rows.first);
  }

  // BANCA 07 — Busca veículos ativos no cache SQLite.
  // Antes disso, tenta sincronizar para atualizar o cache, se possível.
  Future<List<JourneyVehicleOption>> loadVehicles() async {
    await trySync();

    final db = await AppDatabase.instance.database;

    final rows = await db.query(
      DatabaseTables.veiculosCache,
      columns: ['id_veiculo', 'marca', 'modelo', 'principal'],
      where: 'ativo = ?',
      whereArgs: [1],
      orderBy: 'principal DESC, marca ASC, modelo ASC',
    );

    return rows
        .map(
          (row) => JourneyVehicleOption(
            idVeiculo: row['id_veiculo'].toString(),
            marca: row['marca']?.toString() ?? '',
            modelo: row['modelo']?.toString() ?? '',
            principal: (row['principal'] as num?)?.toInt() == 1,
          ),
        )
        .toList();
  }

  // BANCA 08 — Início da jornada: valida se já existe uma aberta,
  // cria UUID e registra DateTime.now(), deixando fim = null.
  Future<JourneySaveResult> start({required String idVeiculo}) async {
    final current = await findInProgress();

    if (current != null) {
      throw Exception('Já existe uma jornada em andamento.');
    }

    final idJornada = const Uuid().v4();

    final inicio = DateTime.now();

    return _save(
      idJornada: idJornada,
      idVeiculo: idVeiculo,
      inicio: inicio,
      fim: null,
      kmRodados: null,
      validateOverlap: true,
    );
  }

  // BANCA 09 — Finalização: recebe horário de fim (ou usa agora)
  // e garante que o horário final seja posterior ao inicial.
  Future<JourneySaveResult> finish({
    required Journey journey,
    DateTime? fim,
    double? kmRodados,
  }) async {
    final fimEfetivo = fim ?? DateTime.now();

    if (!fimEfetivo.isAfter(journey.inicio)) {
      throw Exception('O horário final deve ser posterior ao início.');
    }

    return _save(
      idJornada: journey.idJornada,
      idVeiculo: journey.idVeiculo,
      inicio: journey.inicio,
      fim: fimEfetivo,
      kmRodados: kmRodados ?? journey.kmRodados,
      validateOverlap: true,
    );
  }

  // BANCA 10 — Cadastro manual: valida ordem cronológica e proíbe
  // horários futuros antes de criar uma nova jornada.
  Future<JourneySaveResult> saveManual({
    required String idVeiculo,
    required DateTime inicio,
    required DateTime fim,
    double? kmRodados,
  }) async {
    if (!fim.isAfter(inicio)) {
      throw Exception('O horário final deve ser posterior ao início.');
    }

    if (inicio.isAfter(DateTime.now()) || fim.isAfter(DateTime.now())) {
      throw Exception('A jornada não pode estar no futuro.');
    }

    return _save(
      idJornada: const Uuid().v4(),
      idVeiculo: idVeiculo,
      inicio: inicio,
      fim: fim,
      kmRodados: kmRodados,
      validateOverlap: true,
    );
  }

  // Edição de jornada: mantém o mesmo UUID e verifica horários.
  Future<JourneySaveResult> update({
    required String idJornada,
    required String idVeiculo,
    required DateTime inicio,
    required DateTime? fim,
    required double? kmRodados,
  }) async {
    if (fim != null && !fim.isAfter(inicio)) {
      throw Exception('O horário final deve ser posterior ao início.');
    }

    if (inicio.isAfter(DateTime.now()) ||
        (fim != null && fim.isAfter(DateTime.now()))) {
      throw Exception('A jornada não pode estar no futuro.');
    }

    return _save(
      idJornada: idJornada,
      idVeiculo: idVeiculo,
      inicio: inicio,
      fim: fim,
      kmRodados: kmRodados,
      validateOverlap: true,
    );
  }

  // Atualiza apenas a quilometragem, reutilizando update().
  Future<JourneySaveResult> updateMileage({
    required Journey journey,
    required double? kmRodados,
  }) {
    return update(
      idJornada: journey.idJornada,
      idVeiculo: journey.idVeiculo,
      inicio: journey.inicio,
      fim: journey.fim,
      kmRodados: kmRodados,
    );
  }

  // Remove o valor de km sem excluir a jornada.
  Future<JourneySaveResult> removeMileage({required Journey journey}) {
    return updateMileage(journey: journey, kmRodados: null);
  }

  // BANCA 11 — Exclusão local-first: remove da base do aparelho,
  // registra uma operação DELETE na outbox e tenta sincronizar.
  Future<bool> delete(String idJornada) async {
    await _localRepository.deleteJornada(idJornada);

    await _localRepository.enqueueDelete(
      entidade: 'jornada',
      registroId: idJornada,
    );

    await trySync();

    return _localRepository.hasPending(
      entidade: 'jornada',
      registroId: idJornada,
    );
  }

  // IDs de jornadas que ainda possuem operações na outbox.
  Future<Set<String>> pendingIds() {
    return _localRepository.pendingRecordIds(entidade: 'jornada');
  }

  // BANCA 12 — Tentativa de sincronização: se não houver backend,
  // a falha é tolerada e os dados permanecem no SQLite/outbox.
  Future<void> trySync() async {
    try {
      await _syncManager.syncNow();
    } catch (_) {
      // Sem backend:
      // mantém SQLite + outbox.
    }
  }

  // BANCA 13 — Fluxo central de salvamento de início, fim e edição:
  // valida, persiste localmente, enfileira e tenta sincronizar.
  Future<JourneySaveResult> _save({
    required String idJornada,
    required String idVeiculo,
    required DateTime inicio,
    required DateTime? fim,
    required double? kmRodados,
    required bool validateOverlap,
  }) async {
    // Quilometragem opcional: positiva, até 999999,99 e no máximo
    // duas casas decimais (conforme as regras deste repositório).
    if (kmRodados != null) {
      if (kmRodados <= 0) {
        throw Exception('A quilometragem deve ser maior que zero.');
      }

      if (kmRodados > 999999.99) {
        throw Exception('Quilometragem acima do limite permitido.');
      }

      final rounded = double.parse(kmRodados.toStringAsFixed(2));

      if ((rounded - kmRodados).abs() > 0.000001) {
        throw Exception('A quilometragem aceita no máximo 2 casas decimais.');
      }
    }

    // Impede conflitos com outras jornadas já salvas localmente.
    if (validateOverlap) {
      await _validateOverlap(idJornada: idJornada, inicio: inicio, fim: fim);
    }

    final now = DateTime.now().toUtc();

    // Payload serializável: datas convertidas para UTC/ISO 8601
    // para armazenamento e sincronização consistentes.
    final payload = <String, dynamic>{
      'id_jornada': idJornada,
      'id_veiculo': idVeiculo,
      'inicio': inicio.toUtc().toIso8601String(),
      'fim': fim?.toUtc().toIso8601String(),
      'km_rodados': kmRodados,
      'atualizado_em': now.toIso8601String(),
    };

    // 1) Grava ou atualiza imediatamente a jornada no SQLite.
    await _localRepository.upsertJornada(payload);

    // 2) Adiciona UPSERT à outbox para enviar ao servidor.
    await _localRepository.enqueueUpsert(
      entidade: 'jornada',
      registroId: idJornada,
      payload: payload,
      atualizadoEm: now,
    );

    // 3) Tenta enviar imediatamente; se não conseguir, fica pendente.
    await trySync();

    final journey = await findOne(idJornada);

    if (journey == null) {
      throw Exception('Não foi possível carregar a jornada salva.');
    }

    final pending = await _localRepository.hasPending(
      entidade: 'jornada',
      registroId: idJornada,
    );

    return JourneySaveResult(journey: journey, pending: pending);
  }

  // BANCA 14 — Detecta períodos sobrepostos entre jornadas locais.
  // A jornada em edição (mesmo UUID) é ignorada na comparação.
  Future<void> _validateOverlap({
    required String idJornada,
    required DateTime inicio,
    required DateTime? fim,
  }) async {
    final journeys = await findAll();

    for (final other in journeys) {
      if (other.idJornada == idJornada) {
        continue;
      }

      final otherEnd = other.fim;

      // Intervalos sobrepostos: início de cada um anterior ao fim do outro.
      // Fim nulo significa jornada ainda aberta.
      final overlaps =
          (fim == null || other.inicio.isBefore(fim)) &&
          (otherEnd == null || otherEnd.isAfter(inicio));

      if (overlaps) {
        if (other.emAndamento) {
          throw Exception('Já existe uma jornada em andamento.');
        }

        throw Exception(
          'Este horário se sobrepõe a outra jornada já registrada.',
        );
      }
    }
  }

  // BANCA 15 — Converte uma linha do SQLite em objeto Journey.
  // AQUI é calculada a duração em minutos das jornadas concluídas:
  // fim.difference(inicio).inMinutes. A tela apenas formata o resultado.
  Journey _journeyFromRow(Map<String, Object?> row) {
    final inicio = DateTime.parse(row['inicio'].toString()).toLocal();

    final fimRaw = row['fim'];

    final fim = fimRaw == null
        ? null
        : DateTime.parse(fimRaw.toString()).toLocal();

    return Journey(
      idJornada: row['id_jornada'].toString(),
      idVeiculo: row['id_veiculo'].toString(),
      inicio: inicio,
      fim: fim,
      kmRodados: (row['km_rodados'] as num?)?.toDouble(),
      duracaoMinutos: fim == null ? null : fim.difference(inicio).inMinutes,
      veiculoMarca: row['veiculo_marca']?.toString(),
      veiculoModelo: row['veiculo_modelo']?.toString(),
      veiculoPlaca: row['veiculo_placa']?.toString(),
    );
  }
}

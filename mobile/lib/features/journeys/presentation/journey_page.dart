// BANCA 01 — Timer: usado para atualizar visualmente o relógio da jornada em andamento.
import 'dart:async';

import 'package:flutter/material.dart';
// BANCA 02 — Riverpod: permite acessar o JourneyRepository pelo provider.
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/journey.dart';
import '../data/journey_repository.dart';
import '../providers/journey_providers.dart';
import 'finish_journey_page.dart';
import 'journey_edit_page.dart';
import 'manual_journey_page.dart';

// BANCA 03 — Tela de jornadas. ConsumerStatefulWidget combina estado de interface
// (loading, erro, jornada atual) com acesso aos providers do Riverpod.
class JourneyPage extends ConsumerStatefulWidget {
  const JourneyPage({super.key});

  @override
  ConsumerState<JourneyPage> createState() => _JourneyPageState();
}

class _JourneyPageState extends ConsumerState<JourneyPage> {
  // Lista de jornadas carregadas do repositório (que consulta o SQLite).
  List<Journey> _journeys = [];
  // IDs de jornadas com operações ainda pendentes de sincronização.
  Set<String> _pendingIds = {};

  // Jornada atualmente em andamento, caso exista.
  Journey? _inProgress;

  bool _loading = true;
  String? _error;

  // Controla a atualização periódica do relógio exibido na tela.
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();

    // BANCA 04 — Atualiza a interface a cada segundo enquanto há jornada aberta.
    // O Timer NÃO grava dados e NÃO calcula os indicadores financeiros.
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _inProgress != null) {
        setState(() {});
      }
    });

    // Ao abrir a tela, tenta sincronizar e depois carrega os registros locais.
    Future.microtask(() => _load(synchronize: true));
  }

  @override
  void dispose() {
    // Libera o timer quando a tela é fechada para evitar atualizações indevidas.
    _clockTimer?.cancel();
    super.dispose();
  }

  // BANCA 05 — Atualiza o estado da tela com jornadas, jornada aberta e pendências.
  // synchronize=true solicita uma tentativa de envio/recebimento antes da leitura.
  Future<void> _load({bool synchronize = false}) async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    try {
      final repository = ref.read(journeyRepositoryProvider);

      // Sincronização opcional: a consulta ao repositório permanece separada.
      if (synchronize) {
        await repository.trySync();
      }

      // As três consultas são iniciadas juntas: histórico, jornada aberta e pendências.
      final results = await Future.wait([
        repository.findAll(),
        repository.findInProgress(),
        repository.pendingIds(),
      ]);

      final journeys = results[0] as List<Journey>;

      final inProgress = results[1] as Journey?;

      final pendingIds = results[2] as Set<String>;

      if (!mounted) {
        return;
      }

      setState(() {
        _journeys = journeys;
        _inProgress = inProgress;
        _pendingIds = pendingIds;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) {
        return;
      }

      setState(() {
        _loading = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  // BANCA 06 — Inicia jornada: escolhe um veículo ativo e delega o salvamento
  // ao JourneyRepository. UUID, horário inicial, SQLite e outbox ficam no repository.
  Future<void> _startJourney() async {
    final repository = ref.read(journeyRepositoryProvider);

    try {
      // Lê veículos disponíveis para seleção (a partir do cache gerenciado pelo repository).
      final vehicles = await repository.loadVehicles();

      if (!mounted) {
        return;
      }

      if (vehicles.isEmpty) {
        _message('Nenhum veículo ativo disponível.');
        return;
      }

      final selected = await showModalBottomSheet<JourneyVehicleOption>(
        context: context,
        showDragHandle: true,
        builder: (context) {
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const ListTile(
                  title: Text(
                    'Selecionar veículo',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),

                for (final vehicle in vehicles)
                  ListTile(
                    leading: Icon(
                      vehicle.principal
                          ? Icons.directions_car_filled
                          : Icons.directions_car_outlined,
                    ),
                    title: Text(vehicle.nome),
                    subtitle: vehicle.principal
                        ? const Text('Veículo principal')
                        : null,
                    onTap: () {
                      Navigator.pop(context, vehicle);
                    },
                  ),

                const SizedBox(height: 8),
              ],
            ),
          );
        },
      );

      if (selected == null) {
        return;
      }

      // Regra de início e persistência acontecem no repository, não nesta tela.
      final result = await repository.start(idVeiculo: selected.idVeiculo);

      if (!mounted) {
        return;
      }

      // Caso o backend não tenha confirmado a sincronização, avisa o motorista.
      if (result.pending) {
        _message('Jornada iniciada no aparelho. Sincronização pendente.');
      }

      await _load();
    } catch (e) {
      if (!mounted) {
        return;
      }

      _message(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  // BANCA 07 — Abre a tela de finalização da jornada em andamento.
  // A validação de horário final e a gravação são feitas no repository.
  Future<void> _finishJourney() async {
    final journey = _inProgress;

    if (journey == null) {
      return;
    }

    final updated = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => FinishJourneyPage(journey: journey),
      ),
    );

    if (updated == true && mounted) {
      await _load();
    }
  }

  // BANCA 08 — Encaminha para o cadastro manual de uma jornada concluída.
  Future<void> _manualJourney() async {
    final updated = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (context) => const ManualJourneyPage()),
    );

    if (updated == true && mounted) {
      await _load();
    }
  }

  // BANCA 09 — Abre a edição da jornada selecionada.
  Future<void> _editJourney(Journey journey) async {
    final updated = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => JourneyEditPage(journey: journey),
      ),
    );

    if (updated == true && mounted) {
      await _load();
    }
  }

  // BANCA 10 — Solicita confirmação antes de excluir.
  // O repository remove localmente e registra a exclusão na outbox de sincronização.
  Future<void> _deleteJourney(Journey journey) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Excluir jornada?'),
        content: const Text(
          'A jornada será removida dos indicadores e do histórico.',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(context, false);
            },
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(context, true);
            },
            child: const Text('Excluir'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) {
      return;
    }

    try {
      // Delega a exclusão ao repository; `pending` indica sincronização pendente.
      final pending = await ref
          .read(journeyRepositoryProvider)
          .delete(journey.idJornada);

      if (!mounted) {
        return;
      }

      if (pending) {
        _message(
          'Jornada removida do aparelho. Exclusão pendente de sincronização.',
        );
      }

      await _load();
    } catch (e) {
      if (!mounted) {
        return;
      }

      _message(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  // Mensagens curtas na interface (SnackBar).
  void _message(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // BANCA 11 — Converte a duração do modelo Journey em texto legível.
  // ATENÇÃO: este método FORMATA a duração; não calcula ganho/hora ou lucro.
  String _durationText(Journey journey) {
    // A duração vem da propriedade `duracao` do objeto Journey.
    final duration = journey.duracao;

    final hours = duration.inHours;

    final minutes = duration.inMinutes.remainder(60);

    final seconds = duration.inSeconds.remainder(60);

    // Jornada aberta: mostra HH:MM:SS, atualizado pelo timer da tela.
    if (journey.emAndamento) {
      return '${hours.toString().padLeft(2, '0')}:'
          '${minutes.toString().padLeft(2, '0')}:'
          '${seconds.toString().padLeft(2, '0')}';
    }

    // Jornada finalizada: mostra horas e minutos, sem segundos.
    return '${hours}h ${minutes}min';
  }

  // Formata uma data/hora para exibição no padrão dia/mês/ano hora:minuto.
  String _formatDateTime(DateTime value) {
    final d = value.day.toString().padLeft(2, '0');

    final m = value.month.toString().padLeft(2, '0');

    final h = value.hour.toString().padLeft(2, '0');

    final min = value.minute.toString().padLeft(2, '0');

    return '$d/$m/${value.year} $h:$min';
  }

  @override
  // BANCA 12 — Constrói a interface: botão de sincronizar, iniciar, finalizar,
  // registrar manualmente e histórico de jornadas.
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Jornadas'),
        actions: [
          IconButton(
            onPressed: _loading ? null : () => _load(synchronize: true),
            tooltip: 'Sincronizar',
            icon: const Icon(Icons.sync),
          ),
        ],
      ),
      floatingActionButton: _inProgress == null
          ? FloatingActionButton.extended(
              onPressed: _startJourney,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Iniciar jornada'),
            )
          : null,
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
          ? _buildError()
          : RefreshIndicator(
              onRefresh: () => _load(synchronize: true),
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
                children: [
                  if (_inProgress != null) _buildInProgress(_inProgress!),

                  if (_inProgress != null) const SizedBox(height: 16),

                  OutlinedButton.icon(
                    onPressed: _manualJourney,
                    icon: const Icon(Icons.edit_calendar_outlined),
                    label: const Text('Registrar jornada manualmente'),
                  ),

                  const SizedBox(height: 20),

                  Text(
                    'Histórico',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),

                  const SizedBox(height: 10),

                  if (_journeys.isEmpty)
                    const Card(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'Nenhuma jornada registrada.',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),

                  for (final journey in _journeys)
                    if (!journey.emAndamento) _buildHistoryCard(journey),
                ],
              ),
            ),
    );
  }

  // BANCA 13 — Cartão da jornada aberta, com relógio e aviso de pendência.
  Widget _buildInProgress(Journey journey) {
    final pending = _pendingIds.contains(journey.idJornada);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.timer_outlined),

                const SizedBox(width: 8),

                const Expanded(
                  child: Text(
                    'Jornada em andamento',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
                  ),
                ),

                if (pending) const Chip(label: Text('Pendente')),
              ],
            ),

            const SizedBox(height: 14),

            Text(
              _durationText(journey),
              style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800),
            ),

            const SizedBox(height: 8),

            Text(
              '${journey.veiculoNome} • '
              '${_formatDateTime(journey.inicio)}',
            ),

            const SizedBox(height: 18),

            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _finishJourney,
                icon: const Icon(Icons.stop_circle_outlined),
                label: const Text('Finalizar jornada'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // BANCA 14 — Item do histórico: veículo, início, duração, km e opções.
  Widget _buildHistoryCard(Journey journey) {
    final pending = _pendingIds.contains(journey.idJornada);

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        contentPadding: const EdgeInsets.all(14),
        leading: const CircleAvatar(child: Icon(Icons.route_outlined)),
        title: Row(
          children: [
            Expanded(
              child: Text(
                journey.veiculoNome,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            if (pending)
              const Padding(
                padding: EdgeInsets.only(left: 8),
                child: Chip(label: Text('Pendente')),
              ),
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            '${_formatDateTime(journey.inicio)}\n'
            '${_durationText(journey)}'
            '${journey.kmRodados == null ? '' : ' • ${journey.kmRodados!.toStringAsFixed(2)} km'}',
          ),
        ),
        trailing: PopupMenuButton<String>(
          onSelected: (value) {
            if (value == 'edit') {
              _editJourney(journey);
            } else if (value == 'delete') {
              _deleteJourney(journey);
            }
          },
          itemBuilder: (context) => const [
            PopupMenuItem(value: 'edit', child: Text('Editar')),
            PopupMenuItem(value: 'delete', child: Text('Excluir')),
          ],
        ),
      ),
    );
  }

  // Exibe falha ao carregar e permite tentar novamente.
  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => _load(synchronize: true),
              icon: const Icon(Icons.refresh),
              label: const Text('Tentar novamente'),
            ),
          ],
        ),
      ),
    );
  }
}

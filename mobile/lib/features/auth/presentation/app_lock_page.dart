// BANCA 01 — Flutter Material fornece os componentes visuais da tela de bloqueio.
// Este arquivo implementa o BLOQUEIO LOCAL do aplicativo (PIN/biometria).
// Ele NÃO é a implementação do bloqueio por assinatura vencida.
import 'package:flutter/material.dart';
// BANCA 02 — Serviços do Flutter usados para limitar a entrada do PIN a dígitos.
import 'package:flutter/services.dart';

// BANCA 03 — Gerenciamento da base local; utilizado ao sair da conta para liberar o usuário atual.
import '../../../core/database/app_database.dart';
// BANCA 04 — Serviço que contém as regras de PIN e autenticação biométrica.
// Para explicar COMO o PIN é verificado ou guardado, abrir app_lock_service.dart.
import '../../../core/security/app_lock_service.dart';
// BANCA 05 — Armazenamento seguro; aqui é usado para limpar a sessão no logout.
import '../../../core/storage/secure_storage.dart';
import '../../../core/theme/app_theme.dart';

import '../../home/presentation/home_page.dart';

import 'login_page.dart';

// BANCA 06 — Tela com estado porque precisa atualizar carregamentos, erro, PIN e biometria.
class AppLockPage extends StatefulWidget {
  const AppLockPage({super.key});

  @override
  State<AppLockPage> createState() => _AppLockPageState();
}

class _AppLockPageState extends State<AppLockPage> {
  // BANCA 07 — Controla o texto digitado no campo de PIN.
  final _pinController = TextEditingController();

  // BANCA 08 — Delegamos a autenticação ao serviço, separando interface e regra de segurança.
  final _service = AppLockService();

  // BANCA 09 — Preferência do usuário: biometria ativada ou não.
  bool _biometriaAtivada = false;

  // BANCA 10 — Confirma se o aparelho pode usar biometria neste momento.
  bool _biometriaDisponivel = false;

  // BANCA 11 — Evita pedidos biométricos simultâneos e atualiza o botão.
  bool _autenticando = false;

  // BANCA 12 — Indica que o PIN está sendo validado e evita envios repetidos.
  bool _verificandoPin = false;

  // BANCA 13 — Oculta os dígitos do PIN por padrão; o ícone alterna sua visibilidade.
  bool _ocultarPin = true;

  // BANCA 14 — Mensagem de erro apresentada na tela, sem alterar a sessão do usuário.
  String? _erro;

  @override
  // BANCA 15 — Inicialização da tela; consulta biometria após o primeiro frame.
  void initState() {
    super.initState();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _inicializar();
    });
  }

  @override
  // BANCA 16 — Libera o controlador do PIN quando a tela sai de uso.
  void dispose() {
    _pinController.dispose();

    super.dispose();
  }

  // BANCA 17 — Verifica se biometria foi habilitada e se está disponível.
  // Caso esteja, tenta abrir a autenticação biométrica automaticamente.
  Future<void> _inicializar() async {
    try {
      final ativada = await _service.isBiometricEnabled();

      final disponivel = ativada ? await _service.canUseBiometrics() : false;

      if (!mounted) {
        return;
      }

      setState(() {
        _biometriaAtivada = ativada;

        _biometriaDisponivel = disponivel;
      });

      if (ativada && disponivel) {
        await Future.delayed(const Duration(milliseconds: 350));

        if (mounted) {
          await _autenticarBiometria();
        }
      }
    } catch (_) {}
  }

  // BANCA 18 — Solicita a verificação biométrica pelo serviço de segurança.
  // Só navega para a Home quando o resultado da autenticação é positivo.
  Future<void> _autenticarBiometria() async {
    if (_autenticando) {
      return;
    }

    setState(() {
      _autenticando = true;
      _erro = null;
    });

    try {
      // A validação propriamente dita é delegada ao AppLockService.
      final ok = await _service.authenticateWithBiometrics();

      if (ok && mounted) {
        _desbloquear();
      }
    } finally {
      if (mounted) {
        setState(() {
          _autenticando = false;
        });
      }
    }
  }

  // BANCA 19 — Lê e valida o PIN: neste ponto exige ao menos 4 caracteres.
  // A verificação real do segredo é feita por AppLockService.verifyPin().
  Future<void> _verificarPin() async {
    final pin = _pinController.text;

    if (pin.length < 4) {
      setState(() {
        _erro = 'Informe seu PIN.';
      });

      return;
    }

    setState(() {
      _verificandoPin = true;
      _erro = null;
    });

    try {
      // O retorno é booleano; a tela NÃO compara diretamente o PIN armazenado.
      final valido = await _service.verifyPin(pin);

      if (!mounted) {
        return;
      }

      if (valido) {
        _desbloquear();

        return;
      }

      _pinController.clear();

      setState(() {
        _erro = 'PIN incorreto.';
      });
    } catch (e) {
      if (!mounted) {
        return;
      }

      setState(() {
        _erro = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) {
        setState(() {
          _verificandoPin = false;
        });
      }
    }
  }

  // BANCA 20 — Em caso de PIN ou biometria válida, substitui a tela pela Home.
  // Não há consulta à assinatura financeira neste método.
  void _desbloquear() {
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => const HomePage()),
    );
  }

  // BANCA 21 — Logout explícito com confirmação; diferente de apenas bloquear a tela.
  // A mensagem informa que o novo login precisará de conexão com a internet.
  Future<void> _sairDaConta() async {
    final confirmar = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          icon: const Icon(Icons.logout),
          title: const Text('Sair da conta?'),
          content: const Text(
            'Você precisará de conexão com a internet para fazer login novamente.',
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
              child: const Text('Sair'),
            ),
          ],
        );
      },
    );

    if (confirmar != true) {
      return;
    }

    // Libera a associação da base local ao usuário atual.
    await AppDatabase.instance.releaseUser();

    // Limpa dados da sessão armazenados pelo SecureStorage.
    await SecureStorage.clearSession();

    if (!mounted) {
      return;
    }

    // Remove as rotas anteriores para impedir retorno à Home pelo botão Voltar.
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (_) => false,
    );
  }

  @override
  // BANCA 22 — Monta a interface: cartão, PIN, biometria, mensagens e logout.
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // BANCA 23 — Impede voltar diretamente pelo navegador de rotas (canPop: false).
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: Container(
          width: double.infinity,
          height: double.infinity,
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [AppTheme.primaryDark, AppTheme.primaryBright],
            ),
          ),
          child: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: Card(
                    elevation: 6,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(26),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(26),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Image.asset(
                            'assets/images/route_cash_logo.png',
                            height: 74,
                            fit: BoxFit.contain,
                          ),

                          const SizedBox(height: 28),

                          Text(
                            'Route Cash bloqueado',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w800,
                            ),
                          ),

                          const SizedBox(height: 7),

                          Text(
                            'Use seu PIN ou biometria para continuar.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),

                          const SizedBox(height: 28),

                          // BANCA 24 — Campo numérico com PIN oculto, até 6 dígitos.
                          // FilteringTextInputFormatter.digitsOnly bloqueia caracteres não numéricos.
                          TextField(
                            controller: _pinController,
                            obscureText: _ocultarPin,
                            keyboardType: TextInputType.number,
                            textInputAction: TextInputAction.done,
                            maxLength: 6,
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly,
                            ],
                            decoration: InputDecoration(
                              labelText: 'PIN',
                              counterText: '',
                              prefixIcon: const Icon(Icons.pin_outlined),
                              suffixIcon: IconButton(
                                onPressed: () {
                                  setState(() {
                                    _ocultarPin = !_ocultarPin;
                                  });
                                },
                                icon: Icon(
                                  _ocultarPin
                                      ? Icons.visibility_outlined
                                      : Icons.visibility_off_outlined,
                                ),
                              ),
                              border: const OutlineInputBorder(),
                            ),
                            onSubmitted: (_) {
                              if (!_verificandoPin) {
                                _verificarPin();
                              }
                            },
                          ),

                          // BANCA 25 — Renderiza a mensagem somente quando há erro.
                          if (_erro != null) ...[
                            const SizedBox(height: 8),
                            Text(
                              _erro!,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: theme.colorScheme.error,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],

                          const SizedBox(height: 16),

                          SizedBox(
                            height: 50,
                            child: FilledButton.icon(
                              onPressed: _verificandoPin ? null : _verificarPin,
                              icon: _verificandoPin
                                  ? const SizedBox(
                                      width: 19,
                                      height: 19,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.lock_open_outlined),
                              label: const Text('Desbloquear'),
                            ),
                          ),

                          // BANCA 26 — Botão de biometria só aparece se ativada e disponível.
                          if (_biometriaAtivada && _biometriaDisponivel) ...[
                            const SizedBox(height: 12),
                            OutlinedButton.icon(
                              onPressed: _autenticando
                                  ? null
                                  : _autenticarBiometria,
                              icon: const Icon(Icons.fingerprint),
                              label: Text(
                                _autenticando
                                    ? 'Verificando...'
                                    : 'Usar biometria',
                              ),
                            ),
                          ],

                          const SizedBox(height: 18),

                          TextButton.icon(
                            onPressed: _sairDaConta,
                            icon: const Icon(Icons.logout),
                            label: const Text('Sair da conta'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

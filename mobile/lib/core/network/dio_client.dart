import 'package:dio/dio.dart';

// Contém as configurações gerais da aplicação,
// incluindo o endereço da API NestJS.
import '../config/app_config.dart';

// Responsável por recuperar o token JWT
// armazenado no dispositivo.
import '../storage/secure_storage.dart';

class DioClient {
  // Cria uma única instância compartilhada do Dio.
  // Os repositories utilizam essa instância
  // para realizar requisições ao backend.
  static final Dio instance = _createDio();

  static Dio _createDio() {
    // Configuração principal da comunicação HTTP.
    final dio = Dio(
      BaseOptions(
        // Endereço base do backend.
        // Exemplo ilustrativo: http://192.168.1.10:3000
        baseUrl: AppConfig.apiBaseUrl,

        // Tempo máximo para estabelecer a conexão.
        connectTimeout: const Duration(seconds: 10),

        // Tempo limite para receber os dados.
        receiveTimeout: const Duration(seconds: 10),

        // Informa que os dados enviados serão em JSON.
        headers: {'Content-Type': 'application/json'},
      ),
    );

    // Interceptador executado antes de cada requisição.
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          // Recupera o JWT salvo após o login.
          final token = await SecureStorage.getToken();

          // Se houver token, adiciona o cabeçalho
          // Authorization automaticamente.
          if (token != null && token.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $token';
          }

          // Continua o envio da requisição.
          handler.next(options);
        },
      ),
    );

    return dio;
  }
}

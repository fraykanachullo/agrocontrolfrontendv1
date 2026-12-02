import 'package:dio/dio.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/network/cuenta_suspendida.dart';
import '../datasources/auth_remote_datasource.dart';
import '../datasources/auth_local_datasource.dart';
import '../models/auth_response_model.dart';
import '../models/user_model.dart';
import '../../domain/entities/user.dart';
import '../../domain/repositories/auth_repository.dart';

/// El servidor contestó (aunque sea para rechazar): no es falta de señal.
bool _respondioElServidor(Object e) => e is DioException && e.response != null && (e.response!.statusCode ?? 500) < 500;

class AuthRepositoryImpl implements AuthRepository {
  final AuthRemoteDatasource _remote;
  final AuthLocalDatasource _local;

  AuthRepositoryImpl(this._remote, this._local);

  @override
  Future<User> login(String email, String password) async {
    await _local.asegurarDueno(email);
    try {
      return await _guardarSesion(await _remote.login(email, password), password: password);
    } catch (e) {
      // Cuenta suspendida desde el panel: se avisa en vez de entrar sin conexión.
      if (esCuentaSuspendida(e)) throw const ServerException(message: mensajeCuentaSuspendida, statusCode: 403);
      final user = await _local.loginOffline(email, password);
      if (user == null) rethrow;
      // Cuenta creada sin señal que el servidor aún no conoce: se crea ahora,
      // así sus datos por fin pueden subir.
      if (_respondioElServidor(e)) {
        try {
          return await _guardarSesion(
            await _remote.register(
              nombre: user.nombreCompleto,
              email: email,
              password: password,
              passwordConfirmation: password,
            ),
            password: password,
          );
        } catch (_) {
          // El correo ya existe con otra contraseña: entra solo sin conexión.
        }
      }
      await _local.saveUser(user);
      return user;
    }
  }

  @override
  Future<User> loginGoogle(String idToken, String email) async {
    await _local.asegurarDueno(email);
    try {
      return await _guardarSesion(await _remote.loginGoogle(idToken));
    } catch (e) {
      if (esCuentaSuspendida(e)) throw const ServerException(message: mensajeCuentaSuspendida, statusCode: 403);
      rethrow;
    }
  }

  @override
  Future<User> register({
    required String nombre,
    required String email,
    required String password,
  }) async {
    await _local.asegurarDueno(email);
    try {
      return await _guardarSesion(
        await _remote.register(
          nombre: nombre,
          email: email,
          password: password,
          passwordConfirmation: password,
        ),
        password: password,
      );
    } catch (e) {
      // El servidor dijo que no (correo ya registrado, dato inválido): no se
      // crea una cuenta local que nunca podría sincronizar.
      if (_respondioElServidor(e)) rethrow;
      // Sin señal: se crea en el teléfono y sube al entrar con internet.
      final user = UserModel(
        id: DateTime.now().millisecondsSinceEpoch.toString(),
        nombreCompleto: nombre,
        email: email,
        planSuscripcion: 'gratuito',
        tenantId: 1,
      );
      await _local.saveUserToDb(user, password: password);
      await _local.saveUser(user);
      await _local.guardarDueno(email);
      return user;
    }
  }

  Future<User> _guardarSesion(AuthResponseModel r, {String? password}) async {
    await _local.saveToken(r.token);
    await _local.saveUser(r.user);
    await _local.saveUserToDb(r.user, password: password);
    await _local.guardarDueno(r.user.email);
    return r.user;
  }

  @override
  Future<User> getCurrentUser() async {
    try {
      return await _remote.getCurrentUser();
    } catch (_) {
      final cached = await _local.getCachedUser();
      if (cached != null) return cached;
      rethrow;
    }
  }

  @override
  Future<void> logout() async {
    try {
      await _remote.logout();
    } catch (_) {
      // Ignore logout errors — clear local data anyway
    }
    await _local.clearAll();
  }

  @override
  Future<void> forgotPassword(String email) async {
    await _remote.forgotPassword(email);
  }

  @override
  Future<void> resetPassword({
    required String email,
    required String token,
    required String password,
  }) async {
    await _remote.resetPassword(
      email: email,
      token: token,
      password: password,
      passwordConfirmation: password,
    );
  }

  @override
  Future<String?> getToken() async {
    return await _local.getToken();
  }

  @override
  Future<User?> getCachedUser() async {
    final user = await _local.getCachedUser();
    // Teléfonos que ya usaban la app: su dueño es quien tiene la sesión abierta.
    if (user != null) await _local.guardarDueno(user.email);
    return user;
  }

  @override
  Future<void> clearAuth() async {
    await _local.clearAll();
  }
}

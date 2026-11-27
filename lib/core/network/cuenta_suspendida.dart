import 'package:dio/dio.dart';

/// El servidor responde 403 con `cuenta_suspendida: true` cuando el
/// administrador suspendió la cuenta desde el panel.
bool esCuentaSuspendida(Object error) {
  if (error is! DioException) return false;
  final r = error.response;
  if (r?.statusCode != 403) return false;
  final datos = r?.data;
  return datos is Map && datos['cuenta_suspendida'] == true;
}

const mensajeCuentaSuspendida =
    'Tu cuenta está suspendida. Comunícate con soporte de AgroControl para reactivarla. Tus datos siguen guardados en el teléfono';

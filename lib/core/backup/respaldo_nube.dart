import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../config/app_config.dart';
import '../network/api_endpoints.dart';
import '../network/dio_client.dart';
import '../providers/app_providers.dart';
import 'respaldo_service.dart';

/// Cada cuánto se sube solo el respaldo completo.
const intervaloRespaldoNube = Duration(hours: 24);

/// Con datos móviles solo se suben solos los respaldos livianos.
const bytesMaximosConDatos = 5 * 1024 * 1024;
const bytesMaximosRespaldo = 50 * 1024 * 1024;

/// Toca subir el respaldo: nunca se subió o ya pasó un día.
bool tocaRespaldar(DateTime? ultimo, DateTime ahora) => ultimo == null || ahora.difference(ultimo) >= intervaloRespaldoNube;

/// Copia guardada en el servidor.
typedef CopiaNube = ({int id, DateTime fecha, int bytes, String sha256});

/// Sube y baja la copia completa del teléfono. Incluye lo que todavía no se
/// sincroniza registro por registro (hojas, fotos, correcciones).
class RespaldoNube {
  final DioClient _cliente;
  final Future<File> Function() _exportar;

  RespaldoNube(this._cliente, {Future<File> Function()? exportar}) : _exportar = exportar ?? RespaldoService().exportar;

  Options get _lento => Options(sendTimeout: const Duration(minutes: 5), receiveTimeout: const Duration(minutes: 5));

  /// Devuelve false si no se subió por no gastar datos móviles.
  Future<bool> subir({bool soloSiEsLiviano = false}) async {
    final zip = await _exportar();
    try {
      final bytes = zip.lengthSync();
      if (bytes > bytesMaximosRespaldo) {
        throw const RespaldoInvalido('El respaldo pesa más de 50 MB. Usa "Guardar respaldo" y compártelo a tu Drive.');
      }
      if (soloSiEsLiviano && bytes > bytesMaximosConDatos) return false;
      final huella = (await sha256.bind(zip.openRead()).first).toString();
      await _cliente.dio.post(
        ApiEndpoints.respaldos,
        data: FormData.fromMap({
          'archivo': await MultipartFile.fromFile(zip.path, filename: 'respaldo.zip'),
          'sha256': huella,
        }),
        options: _lento,
      );
      return true;
    } finally {
      if (zip.existsSync()) zip.deleteSync();
    }
  }

  Future<List<CopiaNube>> listar() async {
    final r = await _cliente.dio.get(ApiEndpoints.respaldos);
    return [
      for (final m in r.data['data'] as List)
        (id: m['id'] as int, fecha: DateTime.parse(m['fecha'] as String).toLocal(), bytes: m['bytes'] as int, sha256: m['sha256'] as String),
    ];
  }

  /// Descarga la copia y comprueba que llegó completa antes de entregarla.
  Future<File> bajar(CopiaNube copia) async {
    final destino = File(p.join((await getTemporaryDirectory()).path, 'respaldo_nube.zip'));
    await _cliente.dio.download(ApiEndpoints.respaldoDescargar(copia.id), destino.path, options: _lento);
    if ((await sha256.bind(destino.openRead()).first).toString() != copia.sha256) {
      destino.deleteSync();
      throw const RespaldoInvalido('El respaldo llegó incompleto. Vuelve a intentarlo.');
    }
    return destino;
  }
}

final respaldoNubeProvider = Provider<RespaldoNube>((ref) => RespaldoNube(ref.watch(dioClientProvider)));

/// Fecha del último respaldo en la nube de este teléfono (null si nunca).
class RespaldoNubeNotifier extends StateNotifier<DateTime?> {
  static const _clave = 'respaldo_nube';
  final RespaldoNube _nube;
  final FlutterSecureStorage _storage;
  Future<void>? _restaurado;
  bool _subiendo = false;

  RespaldoNubeNotifier(this._nube, this._storage) : super(null) {
    _restaurado = _leer();
  }

  Future<void> _leer() async {
    try {
      state = DateTime.tryParse(await _storage.read(key: _clave) ?? '');
    } catch (_) {}
  }

  Future<void> _marcar() async {
    state = DateTime.now();
    await _storage.write(key: _clave, value: state!.toIso8601String());
  }

  Future<void> subirAhora() async {
    await _nube.subir();
    await _marcar();
  }

  /// Otra cuenta entró en este teléfono: la fecha ya no es suya.
  Future<void> olvidar() async {
    state = null;
    await _storage.delete(key: _clave);
  }

  /// Una vez al día, cuando el servidor respondió. Si falla se reintenta en
  /// la próxima sincronización, sin molestar al agricultor.
  Future<void> subirSiToca() async {
    if (_subiendo) return;
    _subiendo = true;
    try {
      await _restaurado;
      if (!tocaRespaldar(state, DateTime.now())) return;
      if (await _storage.read(key: AppConfig.tokenKey) == null) return;
      final red = await Connectivity().checkConnectivity();
      if (await _nube.subir(soloSiEsLiviano: !red.contains(ConnectivityResult.wifi))) await _marcar();
    } catch (_) {
    } finally {
      _subiendo = false;
    }
  }
}

final ultimoRespaldoNubeProvider = StateNotifierProvider<RespaldoNubeNotifier, DateTime?>(
  (ref) => RespaldoNubeNotifier(ref.watch(respaldoNubeProvider), ref.watch(secureStorageProvider)),
);

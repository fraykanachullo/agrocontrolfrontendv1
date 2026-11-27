import 'dart:async';
import 'package:dio/dio.dart';
import '../network/cuenta_suspendida.dart';
import '../network/connectivity_service.dart';
import '../network/dio_client.dart';
import '../network/api_endpoints.dart';
import '../database/app_database.dart';
import 'remote_merge.dart';
import 'sync_queue_service.dart';

enum SyncStatus { idle, syncing, error }

/// Por qué no subió todo. `ninguna` = el servidor respondió.
enum FallaSync { ninguna, enCurso, sinConexion, sinSesion, cuentaSuspendida, servidor }

/// Resultado de una sincronización, para decirle al agricultor qué pasó.
class ResultadoSync {
  final int subidos;
  /// Registros que el servidor no aceptó, por tabla. Siguen en la cola.
  final Map<String, int> rechazados;
  final FallaSync falla;

  const ResultadoSync({this.subidos = 0, this.rechazados = const {}, this.falla = FallaSync.ninguna});

  int get totalRechazados => rechazados.values.fold(0, (a, b) => a + b);
  bool get todoBien => falla == FallaSync.ninguna && totalRechazados == 0;

  static const _nombres = {
    'campanas': ('campaña', 'campañas'),
    'actividades': ('labor', 'labores'),
    'transacciones': ('movimiento', 'movimientos'),
    'cosechas': ('despacho', 'despachos'),
  };

  /// Texto corto para mostrar después de tocar "Sincronizar".
  String get mensaje {
    switch (falla) {
      case FallaSync.enCurso:
        return 'Ya se está sincronizando';
      case FallaSync.sinConexion:
        return 'Sin internet: tus datos siguen en el teléfono y se subirán luego';
      case FallaSync.sinSesion:
        return 'Tu sesión en el servidor venció. Cierra sesión y vuelve a entrar con internet para subir tus datos';
      case FallaSync.cuentaSuspendida:
        return mensajeCuentaSuspendida;
      case FallaSync.servidor:
        return 'El servidor no respondió: tus datos siguen en el teléfono y se reintentará luego';
      case FallaSync.ninguna:
        break;
    }
    if (totalRechazados == 0) {
      return subidos == 0 ? 'Todo al día' : 'Sincronizado: ${subidos == 1 ? '1 cambio subido' : '$subidos cambios subidos'}';
    }
    final partes = rechazados.entries.map((e) {
      final (uno, varios) = _nombres[e.key] ?? ('registro', 'registros');
      return '${e.value} ${e.value == 1 ? uno : varios}';
    }).join(', ');
    final verbo = totalRechazados == 1 ? 'no fue aceptado' : 'no fueron aceptados';
    final antes = subidos > 0 ? 'Se subieron $subidos. ' : '';
    return '$antes$partes $verbo por el servidor; siguen guardados en el teléfono';
  }
}

/// Clasifica un error de red: 401 es sesión vencida; sin respuesta es sin conexión.
FallaSync fallaDeError(Object e) {
  if (esCuentaSuspendida(e)) return FallaSync.cuentaSuspendida;
  if (e is DioException) {
    final codigo = e.response?.statusCode;
    if (codigo == 401) return FallaSync.sinSesion;
    if (codigo == null) return FallaSync.sinConexion;
  }
  return FallaSync.servidor;
}

class SyncManager {
  final SyncQueueService _queueService;
  final DioClient _dioClient;
  final ConnectivityService _connectivityService;

  StreamSubscription? _connectivitySubscription;
  Timer? _periodicRefresh;
  final StreamController<SyncStatus> _statusController =
      StreamController<SyncStatus>.broadcast();
  final StreamController<int> _pendingCountController =
      StreamController<int>.broadcast();

  /// Se llama cada vez que el servidor responde bien (subida o descarga).
  final void Function(DateTime)? onServerOk;

  SyncManager(this._queueService, this._dioClient, this._connectivityService, {this.onServerOk});

  Stream<SyncStatus> get statusStream => _statusController.stream;
  Stream<int> get pendingCountStream => _pendingCountController.stream;
  SyncStatus _currentStatus = SyncStatus.idle;
  SyncStatus get currentStatus => _currentStatus;

  void init() {
    _connectivitySubscription = _connectivityService.statusStream.listen((status) {
      if (status == ConnectivityStatus.online) {
        syncPending();
      }
    });
    _refreshPendingCount();
    _periodicRefresh = Timer.periodic(const Duration(seconds: 10), (_) => _refreshPendingCount());
    Future.delayed(const Duration(seconds: 3), () => syncPending());
  }

  Future<void> refreshPendingCount() async {
    await _refreshPendingCount();
  }

  /// Orden de subida: primero las campañas, para que el servidor ya las tenga
  /// cuando lleguen sus labores, gastos y despachos.
  static const _ordenTablas = ['campanas', 'actividades', 'transacciones', 'cosechas'];

  Future<ResultadoSync> syncPending() async {
    if (_currentStatus == SyncStatus.syncing) return const ResultadoSync(falla: FallaSync.enCurso);

    final isOnline = await _connectivityService.isConnected;
    if (!isOnline) return const ResultadoSync(falla: FallaSync.sinConexion);

    _updateStatus(SyncStatus.syncing);

    var subidos = 0;
    final rechazados = <String, int>{};
    var falla = FallaSync.ninguna;
    try {
      final pending = await _queueService.getPending();
      lotes:
      for (final tabla in _ordenTablas) {
        final deTabla = pending.where((o) => o.tabla == tabla);
        // Las ediciones ('update') se quedan en la cola: el servidor aún no las recibe.
        for (final operacion in const ['create', 'liquidar']) {
          final ops = deTabla.where((o) => o.operacion == operacion).toList();
          if (ops.isEmpty) continue;
          final lote = await _syncBatch(tabla, operacion, ops);
          subidos += lote.subidos;
          if (lote.rechazados > 0) rechazados[tabla] = (rechazados[tabla] ?? 0) + lote.rechazados;
          if (lote.falla != FallaSync.ninguna) {
            falla = lote.falla;
            break lotes; // sin sesión o sin servidor, los demás lotes fallarían igual
          }
        }
      }
    } catch (e) {
      falla = FallaSync.servidor;
    }

    await _refreshPendingCount();
    final resultado = ResultadoSync(subidos: subidos, rechazados: rechazados, falla: falla);
    if (resultado.todoBien) onServerOk?.call(DateTime.now());
    _updateStatus(resultado.todoBien ? SyncStatus.idle : SyncStatus.error);
    return resultado;
  }

  /// Sube un lote. Lo que el servidor rechaza o no llega se queda en la cola
  /// para reintentar: nunca se descarta sin subir.
  Future<({int subidos, int rechazados, FallaSync falla})> _syncBatch(
      String tabla, String operacion, List<SyncOperation> operations) async {
    final endpoint = _getEndpoint(tabla, operacion);
    if (endpoint == null) return (subidos: 0, rechazados: operations.length, falla: FallaSync.ninguna);

    final registros = operations.map((op) => {
      ...op.datos,
      'uuid_local': op.uuidLocal,
    }).toList();

    try {
      final response = await _dioClient.dio.post(endpoint, data: {'registros': registros});
      if (response.statusCode != 200) return (subidos: 0, rechazados: 0, falla: FallaSync.servidor);

      final data = response.data['data'];
      final confirmados = data['confirmados'] as List<dynamic>? ?? [];
      for (final confirmado in confirmados) {
        final uuid = confirmado['uuid_local'] as String;
        await _queueService.markRecordSynced(tabla, uuid, confirmado['id_remoto'] as int);
        for (final op in operations.where((o) => o.uuidLocal == uuid && o.id != null)) {
          await _queueService.delete(op.id!);
        }
      }

      final rechazados = data['rechazados'] as List<dynamic>? ?? [];
      for (final rechazado in rechazados) {
        for (final op in operations.where((o) => o.uuidLocal == rechazado['uuid_local'] && o.id != null)) {
          await _queueService.incrementAttempts(op.id!);
        }
      }
      return (subidos: confirmados.length, rechazados: rechazados.length, falla: FallaSync.ninguna);
    } catch (e) {
      final falla = fallaDeError(e);
      if (falla != FallaSync.sinSesion && falla != FallaSync.cuentaSuspendida) {
        for (final op in operations.where((o) => o.id != null)) {
          await _queueService.incrementAttempts(op.id!);
        }
      }
      return (subidos: 0, rechazados: 0, falla: falla);
    }
  }

  String? _getEndpoint(String tabla, String operacion) {
    if (tabla == 'cosechas' && operacion == 'liquidar') {
      return ApiEndpoints.syncCosechasLiquidar;
    }
    switch (tabla) {
      case 'campanas':
        return ApiEndpoints.syncCampanas;
      case 'actividades':
        return ApiEndpoints.syncActividades;
      case 'transacciones':
        return ApiEndpoints.syncTransacciones;
      case 'cosechas':
        return ApiEndpoints.syncCosechas;
      default:
        return null;
    }
  }

  /// Descarga los cambios del servidor y dice por qué falló, si falló.
  Future<FallaSync> pullRemoteChanges() async {
    final isOnline = await _connectivityService.isConnected;
    if (!isOnline) return FallaSync.sinConexion;

    try {
      final response = await _dioClient.dio.get(
        ApiEndpoints.syncPull(DateTime.now().subtract(const Duration(days: 30))),
      );
      if (response.statusCode != 200) return FallaSync.servidor;
      await mezclarDatosRemotos(await AppDatabase.database, response.data['data'] as Map<String, dynamic>);
      onServerOk?.call(DateTime.now());
      return FallaSync.ninguna;
    } catch (e) {
      return fallaDeError(e);
    }
  }

  /// Sube lo pendiente y luego baja lo del servidor. Es lo que hace el botón
  /// "Sincronizar"; el resultado trae el texto para el agricultor.
  Future<ResultadoSync> sincronizarTodo() async {
    final subida = await syncPending();
    if (subida.falla != FallaSync.ninguna) return subida;
    final bajada = await pullRemoteChanges();
    return ResultadoSync(subidos: subida.subidos, rechazados: subida.rechazados, falla: bajada);
  }

  void _updateStatus(SyncStatus status) {
    _currentStatus = status;
    _statusController.add(status);
  }

  Future<void> _refreshPendingCount() async {
    final count = await _queueService.getPendingCount();
    _pendingCountController.add(count);
  }

  void dispose() {
    _periodicRefresh?.cancel();
    _connectivitySubscription?.cancel();
    _statusController.close();
    _pendingCountController.close();
  }
}

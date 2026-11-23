import 'dart:async';
import '../network/connectivity_service.dart';
import '../network/dio_client.dart';
import '../network/api_endpoints.dart';
import '../database/app_database.dart';
import 'remote_merge.dart';
import 'sync_queue_service.dart';

enum SyncStatus { idle, syncing, error }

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

  Future<void> syncPending() async {
    if (_currentStatus == SyncStatus.syncing) return;

    final isOnline = await _connectivityService.isConnected;
    if (!isOnline) return;

    _updateStatus(SyncStatus.syncing);

    try {
      final pending = await _queueService.getPending();
      var todoBien = true;
      for (final tabla in _ordenTablas) {
        final deTabla = pending.where((o) => o.tabla == tabla);
        final altas = deTabla.where((o) => o.operacion == 'create').toList();
        final liquidaciones = deTabla.where((o) => o.operacion == 'liquidar').toList();
        // Las ediciones ('update') se quedan en la cola: el servidor aún no las recibe.
        if (altas.isNotEmpty) todoBien &= await _syncBatch(tabla, 'create', altas);
        if (liquidaciones.isNotEmpty) todoBien &= await _syncBatch(tabla, 'liquidar', liquidaciones);
      }

      await _refreshPendingCount();
      if (todoBien) onServerOk?.call(DateTime.now());
      _updateStatus(todoBien ? SyncStatus.idle : SyncStatus.error);
    } catch (e) {
      _updateStatus(SyncStatus.error);
    }
  }

  /// Sube un lote. Lo que el servidor rechaza o no llega se queda en la cola
  /// para reintentar: nunca se descarta sin subir. Devuelve true si todo subió.
  Future<bool> _syncBatch(String tabla, String operacion, List<SyncOperation> operations) async {
    final endpoint = _getEndpoint(tabla, operacion);
    if (endpoint == null) return false;

    final registros = operations.map((op) => {
      ...op.datos,
      'uuid_local': op.uuidLocal,
    }).toList();

    try {
      final response = await _dioClient.dio.post(endpoint, data: {'registros': registros});
      if (response.statusCode != 200) return false;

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
      return rechazados.isEmpty;
    } catch (e) {
      for (final op in operations.where((o) => o.id != null)) {
        await _queueService.incrementAttempts(op.id!);
      }
      return false;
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

  /// Descarga los cambios del servidor. Devuelve `true` si respondió.
  Future<bool> pullRemoteChanges() async {
    final isOnline = await _connectivityService.isConnected;
    if (!isOnline) return false;

    try {
      final response = await _dioClient.dio.get(
        ApiEndpoints.syncPull(DateTime.now().subtract(const Duration(days: 30))),
      );
      if (response.statusCode == 200) {
        await mezclarDatosRemotos(await AppDatabase.database, response.data['data'] as Map<String, dynamic>);
        onServerOk?.call(DateTime.now());
        return true;
      }
    } catch (_) {}
    return false;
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

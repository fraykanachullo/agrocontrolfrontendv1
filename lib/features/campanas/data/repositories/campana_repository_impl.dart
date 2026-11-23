import 'package:intl/intl.dart';
import '../datasources/campana_local_datasource.dart';
import '../../domain/entities/campana.dart';
import '../../domain/repositories/campana_repository.dart';
import '../../../../core/sync/sync_queue_service.dart';

/// Usuario dueño de los datos locales. Aún fijo: falta tomarlo de la sesión.
const kLocalUserId = 2;

/// Las campañas se leen y escriben solo en la base del teléfono; el servidor
/// se toca únicamente en la sincronización, que relaciona los registros por
/// su uuid. (Antes se mezclaban los id del servidor con los locales, y una
/// campaña del servidor podía pisar a otra del teléfono con el mismo número.)
class CampanaRepositoryImpl implements CampanaRepository {
  final CampanaLocalDatasource _local;
  final SyncQueueService _syncQueue;
  final int _userId;

  CampanaRepositoryImpl(this._local, this._syncQueue, {int userId = kLocalUserId}) : _userId = userId;

  @override
  Future<List<Campana>> listCampanas() => _local.listCampanas(_userId);

  @override
  Future<Campana> getCampana(int id) async {
    final campana = await _local.getCampana(id);
    if (campana == null) throw StateError('Campaña $id no encontrada');
    return campana;
  }

  @override
  Future<Campana> createCampana({
    required String nombre,
    required String cultivo,
    required double extension,
    required String tipoExtension,
    required DateTime fechaInicio,
    double? latitud,
    double? longitud,
    int? terrenoId,
    String? variedad,
  }) async {
    final uuidLocal = SyncQueueService.generateUuid();
    final fecha = fechaInicio.toIso8601String().substring(0, 10);
    final id = await _local.insertCampana({
      'user_id': _userId,
      'nombre': nombre,
      'cultivo': cultivo,
      'extension': extension,
      'tipo_extension': tipoExtension,
      'latitud': latitud,
      'longitud': longitud,
      'estado': 'activa',
      'fecha_inicio': fecha,
      'terreno_id': terrenoId,
      'variedad': variedad,
      'created_at': DateTime.now().toIso8601String(),
      'is_synced': 0,
      'uuid_local': uuidLocal,
    });
    await _syncQueue.enqueue(
      tabla: 'campanas',
      operacion: 'create',
      uuidLocal: uuidLocal,
      datos: {
        'nombre': nombre,
        'cultivo': cultivo,
        'extension': extension,
        'tipo_extension': tipoExtension,
        'latitud': latitud,
        'longitud': longitud,
        'estado': 'activa',
        'fecha_inicio': fecha,
      },
    );
    return getCampana(id);
  }

  @override
  Future<Campana> updateCampana(int id, {String? nombre, String? cultivo}) async {
    final data = <String, dynamic>{
      'nombre': ?nombre,
      'cultivo': ?cultivo,
    };
    await _local.updateCampana(id, data);
    await _encolarCambio(id, data);
    return getCampana(id);
  }

  @override
  Future<Campana> cerrarCampana(int id) async {
    final data = {
      'estado': 'cerrada',
      'fecha_cierre': DateFormat('yyyy-MM-dd').format(DateTime.now()),
    };
    await _local.updateCampana(id, data);
    await _encolarCambio(id, data);
    return getCampana(id);
  }

  @override
  Future<void> registrarSiembra(int id, DateTime fecha) async {
    final data = {'fecha_siembra': DateFormat('yyyy-MM-dd').format(fecha)};
    await _local.updateCampana(id, data);
    await _encolarCambio(id, data);
  }

  /// Si la campaña aún no subió, el cambio va dentro de su alta; si ya subió,
  /// queda como cambio pendiente (el servidor todavía no recibe ediciones).
  Future<void> _encolarCambio(int id, Map<String, dynamic> data) async {
    final uuid = await _local.uuidDe('campanas', id);
    if (uuid != null && await _syncQueue.actualizarAlta('campanas', uuid, data)) return;
    await _syncQueue.enqueue(tabla: 'campanas', operacion: 'update', uuidLocal: uuid, datos: data);
  }
}

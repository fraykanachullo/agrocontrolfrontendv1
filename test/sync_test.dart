import 'dart:convert';
import 'dart:typed_data';
import 'package:agrocontrol/core/database/app_database.dart';
import 'package:agrocontrol/core/network/connectivity_service.dart';
import 'package:agrocontrol/core/network/dio_client.dart';
import 'package:agrocontrol/core/sync/remote_merge.dart';
import 'package:agrocontrol/core/sync/sync_manager.dart';
import 'package:agrocontrol/core/sync/sync_queue_service.dart';
import 'package:agrocontrol/features/campanas/data/datasources/campana_local_datasource.dart';
import 'package:agrocontrol/features/campanas/data/repositories/campana_repository_impl.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Servidor falso: responde según la ruta pedida.
class _Servidor implements HttpClientAdapter {
  final ResponseBody Function(RequestOptions) responder;
  _Servidor(this.responder);

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body, Future<void>? cancel) async =>
      responder(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(int codigo, Object datos) => ResponseBody.fromString(
      jsonEncode(datos),
      codigo,
      headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
    );

class _ClienteFalso extends DioClient {
  final Dio _falso;
  _ClienteFalso(HttpClientAdapter adaptador) : _falso = Dio(BaseOptions(baseUrl: 'http://servidor')) {
    _falso.httpClientAdapter = adaptador;
  }
  @override
  Dio get dio => _falso;
}

class _ConInternet extends ConnectivityService {
  final bool hay;
  _ConInternet(this.hay);
  @override
  Future<bool> get isConnected async => hay;
}

/// Pruebas de la sincronización con una base SQLite real (en la PC).
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    await AppDatabase.close();
    await deleteDatabase(join(await getDatabasesPath(), AppDatabase.nombreArchivo));
  });

  tearDownAll(AppDatabase.close);

  final repo = CampanaRepositoryImpl(CampanaLocalDatasource(), SyncQueueService());

  Future<int> nuevaCampana([String nombre = 'Tomate 2026']) async => (await repo.createCampana(
        nombre: nombre,
        cultivo: 'Tomate',
        extension: 2,
        tipoExtension: 'hectarea',
        fechaInicio: DateTime(2026, 5, 1),
      ))
          .id;

  Future<Map<String, dynamic>> fila(String tabla, int id) async =>
      (await (await AppDatabase.database).query(tabla, where: 'id = ?', whereArgs: [id])).single;

  test('la cola sube cada registro con su mismo uuid', () async {
    final id = await nuevaCampana();
    final campana = await fila('campanas', id);
    final [op] = await SyncQueueService().getPending();
    expect(op.uuidLocal, campana['uuid_local']);
  });

  test('al confirmar se guarda el id del servidor sin cambiar el id local', () async {
    final id = await nuevaCampana();
    final uuid = (await fila('campanas', id))['uuid_local'] as String;
    await SyncQueueService().markRecordSynced('campanas', uuid, 9000);
    final campana = await fila('campanas', id);
    expect(campana['id_remoto'], 9000);
    expect(campana['is_synced'], 1);
  });

  test('cerrar una campaña que aún no sube corrige su alta en vez de crear otra', () async {
    final id = await nuevaCampana();
    await repo.cerrarCampana(id);
    final [op] = await SyncQueueService().getPending();
    expect(op.operacion, 'create');
    expect(op.datos['estado'], 'cerrada');
  });

  test('un gasto borrado antes de subir no llega al servidor', () async {
    final campana = await nuevaCampana();
    final db = await AppDatabase.database;
    final uuid = SyncQueueService.generateUuid();
    final id = await db.insert('transacciones', {
      'campana_id': campana,
      'tipo': 'gasto',
      'monto': 100,
      'fecha': '2026-11-01',
      'created_at': '2026-11-01',
      'uuid_local': uuid,
    });
    await SyncQueueService().enqueue(tabla: 'transacciones', operacion: 'create', uuidLocal: uuid, datos: {'monto': 100});

    await CampanaLocalDatasource().updateTransaccion(id, {'monto': 80});
    var ops = await SyncQueueService().getPendingByTable('transacciones');
    expect(ops.single.datos['monto'], 80);

    await CampanaLocalDatasource().deleteTransaccion(id);
    ops = await SyncQueueService().getPendingByTable('transacciones');
    expect(ops, isEmpty);
  });

  test('al actualizar se rehace la cola vieja con el uuid de cada registro', () async {
    final id = await nuevaCampana();
    final db = await AppDatabase.database;
    final uuidCampana = (await fila('campanas', id))['uuid_local'];
    await db.insert('transacciones', {
      'campana_id': id,
      'tipo': 'gasto',
      'monto': 90,
      'fecha': '2026-10-01',
      'created_at': '2026-10-01',
      'uuid_local': 'uuid-del-gasto',
    });
    // Cola como la dejaba la versión anterior: uuid al azar en cada operación.
    await db.delete('sync_queue');
    await SyncQueueService().enqueue(tabla: 'transacciones', operacion: 'create', datos: {'monto': 90});
    await SyncQueueService().enqueue(tabla: 'cosechas', operacion: 'liquidar', datos: {'cosecha_uuid': 'uuid-del-despacho'});

    await AppDatabase.reconstruirColaDeAltas(db);

    final ops = await SyncQueueService().getPending();
    final altaGasto = ops.singleWhere((o) => o.tabla == 'transacciones' && o.uuidLocal == 'uuid-del-gasto');
    expect(altaGasto.datos['campana_uuid'], uuidCampana);
    expect(ops.where((o) => o.tabla == 'campanas' && o.uuidLocal == uuidCampana), hasLength(1));
    // Ninguna alta queda con un uuid que no exista en su tabla.
    for (final op in ops.where((o) => o.operacion == 'create')) {
      expect(await db.query(op.tabla, where: 'uuid_local = ?', whereArgs: [op.uuidLocal]), hasLength(1));
    }
    expect(ops.singleWhere((o) => o.operacion == 'liquidar').uuidLocal, 'uuid-del-despacho');
  });

  test('lo que baja del servidor no pisa una campaña local con el mismo número', () async {
    final id = await nuevaCampana('Mi campaña');
    final db = await AppDatabase.database;
    await mezclarDatosRemotos(db, {
      'campanas': [
        {'id': id, 'uuid_local': 'otra-uuid', 'nombre': 'Campaña del servidor', 'cultivo': 'Ají', 'estado': 'activa'},
      ],
    });
    expect((await fila('campanas', id))['nombre'], 'Mi campaña');
    expect(await db.query('campanas', where: 'uuid_local = ?', whereArgs: ['otra-uuid']), hasLength(1));
  });

  test('los gastos remotos se cuelgan de la campaña local correcta y no se duplican', () async {
    final id = await nuevaCampana();
    final db = await AppDatabase.database;
    final uuid = (await fila('campanas', id))['uuid_local'];
    final datos = {
      'campanas': [
        {'id': 77, 'uuid_local': uuid, 'nombre': 'Tomate 2026', 'cultivo': 'Tomate', 'estado': 'activa'},
      ],
      'transacciones': [
        {'id': 501, 'uuid_local': 'gasto-web', 'campana_id': 77, 'tipo': 'egreso', 'monto': 250, 'fecha': '2026-11-02'},
      ],
    };
    await mezclarDatosRemotos(db, datos);
    await mezclarDatosRemotos(db, jsonDecode(jsonEncode(datos)) as Map<String, dynamic>);

    final gastos = await db.query('transacciones', where: 'uuid_local = ?', whereArgs: ['gasto-web']);
    expect(gastos, hasLength(1));
    expect(gastos.single['campana_id'], id);
    expect(gastos.single['tipo'], 'gasto');
    expect((await fila('campanas', id))['id_remoto'], 77);
  });

  // ── Resultado de "Sincronizar": qué se le dice al agricultor ──

  Future<void> limpiarCola() async => (await AppDatabase.database).delete('sync_queue');

  /// Deja en la cola solo esta alta (la base de depuración trae datos de demo).
  Future<void> encolar(String tabla, String uuid) async {
    await limpiarCola();
    await SyncQueueService().enqueue(tabla: tabla, operacion: 'create', uuidLocal: uuid, datos: {'x': 1});
  }

  Future<void> encolarOtro(String tabla, String uuid) =>
      SyncQueueService().enqueue(tabla: tabla, operacion: 'create', uuidLocal: uuid, datos: {'x': 1});

  SyncManager manager(ResponseBody Function(RequestOptions) responder, {bool internet = true}) =>
      SyncManager(SyncQueueService(), _ClienteFalso(_Servidor(responder)), _ConInternet(internet));

  group('mensaje para el agricultor', () {
    test('todo subido', () {
      expect(const ResultadoSync(subidos: 3).mensaje, 'Sincronizado: 3 cambios subidos');
      expect(const ResultadoSync().mensaje, 'Todo al día');
    });

    test('rechazados dice cuáles y que siguen en el teléfono', () {
      const r = ResultadoSync(subidos: 9, rechazados: {'cosechas': 2});
      expect(r.mensaje, 'Se subieron 9. 2 despachos no fueron aceptados por el servidor; siguen guardados en el teléfono');
      expect(r.todoBien, isFalse);
    });

    test('sin sesión pide volver a entrar', () {
      expect(const ResultadoSync(falla: FallaSync.sinSesion).mensaje, contains('vuelve a entrar'));
    });
  });

  test('sin sesión en el servidor (401) avisa y no toca la cola', () async {
    await encolar('campanas', 'c-1');
    final r = await manager((_) => _json(401, {'message': 'Unauthenticated.'})).sincronizarTodo();

    expect(r.falla, FallaSync.sinSesion);
    final [op] = await SyncQueueService().getPending();
    expect(op.intentos, 0);
  });

  test('cuenta suspendida (403) avisa y no gasta intentos', () async {
    await encolar('campanas', 'c-1');
    final r = await manager((_) => _json(403, {'success': false, 'cuenta_suspendida': true})).sincronizarTodo();

    expect(r.falla, FallaSync.cuentaSuspendida);
    expect(r.mensaje, contains('suspendida'));
    final [op] = await SyncQueueService().getPending();
    expect(op.intentos, 0);
  });

  test('un 403 que no es suspensión es un error del servidor', () async {
    await encolar('campanas', 'c-1');
    final r = await manager((_) => _json(403, {'message': 'No tienes permiso'})).sincronizarTodo();
    expect(r.falla, FallaSync.servidor);
  });

  test('sin internet no llama al servidor', () async {
    await encolar('campanas', 'c-1');
    var llamadas = 0;
    final r = await manager((_) {
      llamadas++;
      return _json(200, {});
    }, internet: false).sincronizarTodo();

    expect(r.falla, FallaSync.sinConexion);
    expect(llamadas, 0);
  });

  test('un despacho rechazado se cuenta y se queda en la cola', () async {
    final db = await AppDatabase.database;
    await db.insert('campanas', {
      'user_id': 2, 'nombre': 'Prueba', 'cultivo': 'Tomate', 'fecha_inicio': '2026-01-01', 'estado': 'activa',
      'created_at': '2026-01-01', 'uuid_local': 'c-1',
    });
    await encolar('campanas', 'c-1');
    await encolarOtro('cosechas', 'd-1');

    final r = await manager((o) {
      if (o.path.contains('pull')) return _json(200, {'success': true, 'data': <String, dynamic>{}});
      if (o.path.contains('cosechas')) {
        return _json(200, {'data': {'confirmados': [], 'rechazados': [{'uuid_local': 'd-1', 'error': 'x'}]}});
      }
      return _json(200, {'data': {'confirmados': [{'uuid_local': 'c-1', 'id_remoto': 5}], 'rechazados': []}});
    }).sincronizarTodo();

    expect(r.subidos, 1);
    expect(r.rechazados, {'cosechas': 1});
    expect(r.falla, FallaSync.ninguna);
    final pendientes = await SyncQueueService().getPending();
    expect(pendientes.map((o) => o.uuidLocal), ['d-1']);
  });
}

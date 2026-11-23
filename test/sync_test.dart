import 'dart:convert';

import 'package:agrocontrol/core/database/app_database.dart';
import 'package:agrocontrol/core/sync/remote_merge.dart';
import 'package:agrocontrol/core/sync/sync_queue_service.dart';
import 'package:agrocontrol/features/campanas/data/datasources/campana_local_datasource.dart';
import 'package:agrocontrol/features/campanas/data/repositories/campana_repository_impl.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
}

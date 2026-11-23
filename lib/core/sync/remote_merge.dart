import 'package:sqflite/sqflite.dart';

import '../../features/campanas/data/repositories/campana_repository_impl.dart' show kLocalUserId;

/// Mezcla lo que baja del servidor con la base del teléfono.
///
/// Reglas: lo del teléfono manda (las ediciones aún son solo locales), los
/// registros se reconocen por su uuid o por el id del servidor (`id_remoto`),
/// y el id local nunca se cambia. Antes se insertaba con el id del servidor y
/// un registro remoto podía pisar a otro local con el mismo número.
Future<void> mezclarDatosRemotos(Database db, Map<String, dynamic> data) async {
  await db.transaction((txn) async {
    for (final c in _lista(data['campanas'])) {
      final local = await _local(txn, 'campanas', c);
      if (local != null) {
        await txn.update('campanas', {'id_remoto': c['id'], 'is_synced': 1}, where: 'id = ?', whereArgs: [local]);
        continue;
      }
      await _insertar(txn, 'campanas', {
        'user_id': kLocalUserId,
        'nombre': c['nombre'],
        'cultivo': c['cultivo'] ?? '',
        'extension': c['extension'],
        'tipo_extension': c['tipo_extension'],
        'latitud': c['latitud'],
        'longitud': c['longitud'],
        'estado': c['estado'],
        'fecha_inicio': c['fecha_inicio'],
        'fecha_cierre': c['fecha_cierre'],
        'created_at': c['created_at'] ?? DateTime.now().toIso8601String(),
        'is_synced': 1,
        'uuid_local': c['uuid_local'],
        'id_remoto': c['id'],
      });
    }

    final campanas = await _mapaRemotoALocal(txn, 'campanas');

    for (final a in _lista(data['actividades'])) {
      final campana = campanas[a['campana_id']];
      if (campana == null || await _local(txn, 'actividades', a) != null) continue;
      await _insertar(txn, 'actividades', {
        'campana_id': campana,
        'descripcion': a['descripcion'],
        'fecha': a['fecha'],
        'created_at': a['created_at'] ?? DateTime.now().toIso8601String(),
        'is_synced': 1,
        'uuid_local': a['uuid_local'],
        'id_remoto': a['id'],
      });
    }

    for (final t in _lista(data['transacciones'])) {
      final campana = campanas[t['campana_id']];
      if (campana == null || await _local(txn, 'transacciones', t) != null) continue;
      await _insertar(txn, 'transacciones', {
        'campana_id': campana,
        'tipo': t['tipo'] == 'egreso' ? 'gasto' : t['tipo'],
        'categoria': t['categoria'],
        'etapa': t['etapa'],
        'monto': t['monto'],
        'descripcion': t['descripcion'],
        'fecha': t['fecha'],
        'estado_pago': t['estado_pago'],
        'created_at': t['created_at'] ?? DateTime.now().toIso8601String(),
        'is_synced': 1,
        'uuid_local': t['uuid_local'],
        'id_remoto': t['id'],
      });
    }

    for (final c in _lista(data['cosechas_envios'])) {
      final campana = campanas[c['campana_id']];
      if (campana == null || await _local(txn, 'cosechas', c) != null) continue;
      await _insertar(txn, 'cosechas', {
        'campana_id': campana,
        'tipo_venta': c['tipo_venta'],
        'modo_cosecha': c['modo_cosecha'],
        'tipo_calculo_venta': c['tipo_calculo_venta'],
        'unidad_empaque': c['unidad_empaque'],
        'total_bultos': c['total_bultos'],
        'peso_total_kg': c['peso_total_kg'],
        'cantidad_unidades': c['cantidad_unidades'],
        'conductor': c['conductor'],
        'mercado_destino': c['mercado_destino'],
        'estado': c['estado'] == 'liquidado' ? 'entregado' : c['estado'],
        'precio_unitario': c['precio_unitario'],
        'descuentos_logistica': c['descuentos_logistica'],
        'monto_neto_final': c['monto_neto_final'],
        'fecha_envio': c['fecha_envio'],
        'fecha_liquidacion': c['fecha_liquidacion'],
        'created_at': c['created_at'] ?? DateTime.now().toIso8601String(),
        'is_synced': 1,
        'uuid_local': c['uuid_local'],
        'id_remoto': c['id'],
      });
    }

    final cosechas = await _mapaRemotoALocal(txn, 'cosechas');

    for (final d in _lista(data['cosecha_envio_detalles'])) {
      final cosecha = cosechas[d['cosecha_envio_id']];
      if (cosecha == null || await _local(txn, 'cosecha_detalles', d) != null) continue;
      await _insertar(txn, 'cosecha_detalles', {
        'cosecha_id': cosecha,
        'categoria': d['categoria'],
        'simbolo': d['simbolo'],
        'posicion_fila': d['posicion_fila'],
        'cantidad_bultos': d['cantidad_bultos'] ?? 0,
        'peso_promedio_bulto_kg': d['peso_promedio_bulto_kg'],
        'peso_kg': d['peso_kg'],
        'precio_venta': d['precio_venta'],
        'monto_parcial': d['monto_parcial'],
        'created_at': DateTime.now().toIso8601String(),
        'is_synced': 1,
        'uuid_local': d['uuid_local'],
        'id_remoto': d['id'],
      });
    }
  });
}

/// Inserta sin los campos vacíos (así valen los valores por defecto de la tabla).
/// Un registro remoto incompleto se salta en vez de frenar toda la descarga.
Future<void> _insertar(DatabaseExecutor db, String tabla, Map<String, dynamic> valores) async {
  try {
    await db.insert(tabla, {...valores}..removeWhere((_, v) => v == null));
  } on DatabaseException {
    // Falta un dato obligatorio: se ignora ese registro.
  }
}

List<Map<String, dynamic>> _lista(Object? v) =>
    (v as List<dynamic>? ?? const []).whereType<Map>().map((m) => m.cast<String, dynamic>()).toList();

/// Id local del registro remoto si ya está en el teléfono (por uuid o por id del servidor).
Future<int?> _local(DatabaseExecutor db, String tabla, Map<String, dynamic> remoto) async {
  final uuid = remoto['uuid_local'];
  final filas = await db.query(
    tabla,
    columns: ['id'],
    where: uuid != null ? 'uuid_local = ? OR id_remoto = ?' : 'id_remoto = ?',
    whereArgs: [?uuid, remoto['id']],
    limit: 1,
  );
  return filas.isEmpty ? null : filas.first['id'] as int;
}

/// id del servidor → id local, para colgar los registros hijos de su campaña o despacho.
Future<Map<Object?, int>> _mapaRemotoALocal(DatabaseExecutor db, String tabla) async {
  final filas = await db.query(tabla, columns: ['id', 'id_remoto'], where: 'id_remoto IS NOT NULL');
  return {for (final f in filas) f['id_remoto']: f['id'] as int};
}

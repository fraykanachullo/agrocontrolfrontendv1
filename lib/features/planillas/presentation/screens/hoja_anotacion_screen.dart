import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';
import '../../../../core/providers/app_providers.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../../core/widgets/form_pieces.dart';
import '../../../../core/widgets/glass.dart';
import '../../../cuaderno/data/datasources/evidencia_local_datasource.dart';
import '../../domain/entities/cierre_filas.dart';
import '../../domain/entities/planilla.dart';
import '../../domain/entities/plantilla_cultivo.dart';
import 'compartir_hoja_screen.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

const _mercadosSugeridos = ['Lima', 'Arequipa', 'Santa Anita', 'Río Seco'];

/// Hoja de anotación de un despacho (RF-COS-06 a RF-COS-12): cuadrícula
/// filas del camión × calidades, con totales automáticos.
class HojaAnotacionScreen extends ConsumerStatefulWidget {
  final int campanaId;
  final String cultivo;
  final int numeroHoja;
  final Planilla? planilla;

  /// Calidades, filas y envase del cultivo para una hoja nueva.
  final PlantillaCultivo plantilla;

  const HojaAnotacionScreen({
    super.key,
    required this.campanaId,
    required this.cultivo,
    required this.numeroHoja,
    required this.plantilla,
    this.planilla,
  });

  @override
  ConsumerState<HojaAnotacionScreen> createState() => _HojaAnotacionScreenState();
}

class _HojaAnotacionScreenState extends ConsumerState<HojaAnotacionScreen> with WidgetsBindingObserver {
  late List<Calidad> _calidades;
  late List<List<int>> _celdas; // [fila][calidad]
  late CierreFilas _cierre;
  final List<(List<Calidad>, List<List<int>>, List<bool>)> _historial = [];

  DateTime _fecha = DateTime.now();
  String _destino = '';
  String _chofer = '';
  String _placa = '';
  String _comisionista = '';
  String _notas = '';
  String? _foto;

  (int fila, int col)? _sel;
  bool _escribiendo = false; // el primer dígito reemplaza el valor de la celda
  bool _dirty = false;
  bool _saving = false;

  /// Lo último guardado en el teléfono (null hasta el primer guardado).
  Planilla? _guardada;
  Timer? _autoguardado;
  Future<void>? _guardando;
  DateTime? _guardadoEn;

  /// Hoja nueva: de qué hoja se copiaron los datos del camión (null si no).
  String? _copiadoDe;

  /// El despacho ya se liquidó: la hoja queda como registro, sin editar.
  bool _liquidada = false;
  bool _pantallaCompleta = false;

  bool get _enviada => _guardada?.estado == 'enviada';

  /// Kilos estimados con el peso por envase de la plantilla (null si no está configurado).
  String? _kilos(int envases) {
    final peso = widget.plantilla.pesoEnvaseKg;
    return peso == null ? null : '≈ ${NumberFormat('#,##0', 'es_419').format(envases * peso)} kg';
  }
  int? get _despachoId => _guardada?.payload['despacho_id'] as int?;
  String get _envase => widget.plantilla.envase;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _guardada = widget.planilla;
    final p = widget.planilla;
    final payload = p?.payload ?? const <String, dynamic>{};

    final guardadas = (payload['calidades'] as List<dynamic>?)?.map((c) => (codigo: c['codigo'] as String, nombre: c['nombre'] as String)).toList();
    _calidades = guardadas ?? List.of(widget.plantilla.calidades);

    final filas = (payload['filas'] as List<dynamic>?) ?? const [];
    _celdas = filas.isEmpty
        ? List.generate(widget.plantilla.filas, (_) => List.filled(_calidades.length, 0))
        : [
            for (final f in filas) [for (final c in _calidades) (((f as Map)['calidades'] as Map?)?[c.codigo] as num?)?.toInt() ?? 0],
          ];
    _cierre = filas.isEmpty
        ? CierreFilas.vacias(_celdas.length)
        : CierreFilas.desdePayload(filas, [for (var f = 0; f < _celdas.length; f++) _totalFila(f)]);

    if (p != null) {
      _fecha = DateTime.tryParse(p.fecha) ?? DateTime.now();
      _destino = p.mercado ?? '';
      _chofer = p.transportista ?? '';
      _placa = payload['placa'] as String? ?? '';
      _comisionista = payload['comisionista'] as String? ?? '';
      _notas = p.notas ?? '';
      _foto = payload['foto'] as String?;
    }
    _verSiSeLiquido();
    if (p == null) _copiarCamionAnterior();
  }

  /// En un día salen varios camiones: la hoja nueva trae destino, chofer,
  /// placa y comisionista de la última hoja de la campaña. No se guarda hasta
  /// que se anote algo, así no quedan hojas vacías.
  Future<void> _copiarCamionAnterior() async {
    final filas = await ref.read(planillaLocalDatasourceProvider).listPlanillas(widget.campanaId);
    for (final m in filas) {
      final ultima = Planilla.fromMap(m);
      final datos = (
        destino: ultima.mercado ?? '',
        chofer: ultima.transportista ?? '',
        placa: ultima.payload['placa'] as String? ?? '',
        comisionista: ultima.payload['comisionista'] as String? ?? '',
      );
      if ([datos.destino, datos.chofer, datos.placa, datos.comisionista].every((v) => v.isEmpty)) continue;
      if (!mounted || _guardada != null) return;
      setState(() {
        _destino = datos.destino;
        _chofer = datos.chofer;
        _placa = datos.placa;
        _comisionista = datos.comisionista;
        _copiadoDe = 'Hoja N.º ${ultima.payload['numero_hoja'] ?? '?'}';
      });
      return;
    }
  }

  void _borrarCopiados() {
    setState(() {
      _destino = _chofer = _placa = _comisionista = '';
      _copiadoDe = null;
    });
    if (_guardada != null) _marcar();
  }

  @override
  void dispose() {
    _autoguardado?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    if (_pantallaCompleta) SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  /// Si la app pasa a segundo plano (llamada, pantalla apagada, cierre), se
  /// guarda al instante: no se pierde nada de lo anotado.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _guardarYa();
  }

  Future<void> _verSiSeLiquido() async {
    final id = _despachoId;
    if (id == null) return;
    final despacho = (await ref.read(campanaLocalDatasourceProvider).listCosechas(widget.campanaId)).where((c) => c['id'] == id).firstOrNull;
    if (mounted && despacho != null && despacho['estado'] != 'pendiente') setState(() => _liquidada = true);
  }

  // ── Cálculos ──

  int _totalFila(int f) => _celdas[f].fold(0, (s, v) => s + v);
  int _totalCol(int c) => _celdas.fold(0, (s, fila) => s + fila[c]);
  int get _total => _celdas.fold(0, (s, fila) => s + fila.fold(0, (a, v) => a + v));

  // ── Edición ──

  void _snapshot() {
    _historial.add((List.of(_calidades), [for (final f in _celdas) List.of(f)], _cierre.copia()));
    if (_historial.length > 50) _historial.removeAt(0);
    _marcar();
  }

  /// Hubo un cambio: se guarda solo, un momento después del último toque.
  void _marcar() {
    _dirty = true;
    _autoguardado?.cancel();
    _autoguardado = Timer(const Duration(milliseconds: 800), _guardarYa);
  }

  void _deshacer() {
    if (_historial.isEmpty) return;
    final (cal, celdas, cerradas) = _historial.removeLast();
    setState(() {
      _calidades = cal;
      _celdas = celdas;
      _cierre.restaurar(cerradas);
      _sel = null;
    });
    _marcar();
  }

  void _seleccionar(int fila, int col) {
    if (_liquidada) return;
    // Fila terminada: no se toca por accidente, primero se pregunta.
    if (!_cierre.editable(fila)) {
      _avisarFilaCerrada(fila, col);
      return;
    }
    HapticFeedback.selectionClick();
    _salirDeFila(fila);
    setState(() {
      _sel = (fila, col);
      _escribiendo = false;
    });
  }

  /// Quita la selección (toque fuera, "Listo"): una fila en corrección se
  /// vuelve a cerrar; una fila a medio anotar sigue abierta.
  void _deseleccionar() {
    if (_sel == null) return;
    _salirDeFila(null);
    setState(() => _sel = null);
  }

  /// La selección deja su fila para ir a [hacia]: si corresponde, la cierra,
  /// la guarda al instante y lo avisa.
  void _salirDeFila(int? hacia) {
    final sel = _sel;
    if (sel == null) return;
    final cerrada = _cierre.alSalir(sel.$1, hacia, conDatos: _totalFila(sel.$1) > 0);
    if (cerrada != null) _filaCerrada(cerrada);
  }

  void _filaCerrada(int f) {
    // "Deshacer" ya no puede cambiar una fila cerrada sin que se note.
    _historial.clear();
    HapticFeedback.mediumImpact();
    _dirty = true;
    _guardarCuandoSePueda();
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        duration: const Duration(milliseconds: 1600),
        content: Text('✓ Fila ${f + 1} cerrada · ${_totalFila(f)} ${_envase}s'),
      ));
  }

  /// Guarda ya; si había un guardado a medias, guarda otra vez al terminar
  /// para que lo último también quede en el teléfono.
  Future<void> _guardarCuandoSePueda() async {
    await _guardarYa();
    if (_dirty && mounted) await _guardarYa();
  }

  Future<void> _avisarFilaCerrada(int fila, int col) async {
    HapticFeedback.heavyImpact();
    final corregir = await showModalBottomSheet<bool>(
      context: context,
      builder: (_) => _FilaCerrada(
        numero: fila + 1,
        total: _totalFila(fila),
        envase: _envase,
        valores: [for (var c = 0; c < _calidades.length; c++) (_calidades[c].codigo, _celdas[fila][c])],
      ),
    );
    if (corregir != true || !mounted) return;
    _salirDeFila(null);
    setState(() {
      _cierre.corregir(fila);
      _sel = (fila, col);
      _escribiendo = false;
    });
  }

  void _cerrarFila(int f) {
    setState(() {
      _cierre.cerrar(f);
      if (_sel?.$1 == f) _sel = null;
    });
    _filaCerrada(f);
  }

  void _setCelda(int value) {
    final sel = _sel;
    if (sel == null) return;
    _snapshot();
    setState(() => _celdas[sel.$1][sel.$2] = value.clamp(0, 9999));
  }

  void _digito(int d) {
    final sel = _sel;
    if (sel == null) return;
    final actual = _celdas[sel.$1][sel.$2];
    final nuevo = _escribiendo ? int.parse('$actual$d') : d;
    if (nuevo > 9999) return;
    _setCelda(nuevo);
    _escribiendo = true;
  }

  void _borrarDigito() {
    final sel = _sel;
    if (sel == null) return;
    final s = '${_celdas[sel.$1][sel.$2]}';
    _setCelda(s.length <= 1 ? 0 : int.parse(s.substring(0, s.length - 1)));
    _escribiendo = true;
  }

  /// Avanza a la siguiente celda: derecha y luego a la fila de abajo.
  void _siguiente() {
    final sel = _sel;
    if (sel == null) return;
    final (f, c) = sel;
    if (c < _calidades.length - 1) return _seleccionar(f, c + 1);
    // Última calidad: la fila se cierra y se sigue en la próxima abierta.
    if (_cierre.corrigiendo == f) return _deseleccionar();
    final proxima = _cierre.siguienteAbierta(f);
    if (proxima != null) return _seleccionar(proxima, 0);
    if (_totalFila(f) > 0) return _cerrarFila(f);
    setState(() => _sel = null);
  }

  void _agregarFila() {
    _snapshot();
    setState(() {
      _celdas.add(List.filled(_calidades.length, 0));
      _cierre.agregar();
    });
  }

  Future<void> _opcionesFila(int f) async {
    if (_liquidada) return;
    // Cerrada: para borrarla también hay que abrirla primero.
    if (!_cierre.editable(f)) return _avisarFilaCerrada(f, 0);
    final accion = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_totalFila(f) > 0)
              ListTile(
                leading: Icon(LucideIcons.circleCheckBig, color: AppColors.accent),
                title: Text('Cerrar fila ${f + 1}'),
                subtitle: Text('${_totalFila(f)} ${_envase}s'),
                onTap: () => Navigator.of(ctx).pop('cerrar'),
              ),
            ListTile(
              leading: Icon(LucideIcons.trash2, color: AppColors.error),
              title: Text('Eliminar fila ${f + 1}', style: TextStyle(color: AppColors.error)),
              subtitle: Text('${_totalFila(f)} bultos'),
              onTap: () => Navigator.of(ctx).pop('eliminar'),
            ),
          ],
        ),
      ),
    );
    if (accion == 'cerrar') return _cerrarFila(f);
    if (accion != 'eliminar') return;
    _snapshot();
    setState(() {
      _celdas.removeAt(f);
      _cierre.quitar(f);
      _sel = null;
    });
  }

  Future<void> _agregarCalidad() async {
    final nueva = await _dialogoCalidad(titulo: 'Nueva calidad');
    if (nueva == null || _calidades.any((c) => c.codigo == nueva.codigo)) return;
    _snapshot();
    setState(() {
      _calidades.add(nueva);
      for (final fila in _celdas) {
        fila.add(0);
      }
    });
  }

  /// Toque largo sobre una columna: renombrar, mover o quitar la calidad.
  Future<void> _opcionesCalidad(int c) async {
    if (_liquidada) return;
    final calidad = _calidades[c];
    final accion = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text('${calidad.codigo} · ${calidad.nombre}', style: Theme.of(ctx).textTheme.titleSmall),
              subtitle: Text('${_totalCol(c)} en esta columna'),
            ),
            ListTile(
              leading: const Icon(LucideIcons.pencil),
              title: const Text('Cambiar símbolo o nombre'),
              onTap: () => Navigator.of(ctx).pop('editar'),
            ),
            if (c > 0)
              ListTile(
                leading: const Icon(LucideIcons.arrowLeft),
                title: const Text('Mover a la izquierda'),
                onTap: () => Navigator.of(ctx).pop('izquierda'),
              ),
            if (c < _calidades.length - 1)
              ListTile(
                leading: const Icon(LucideIcons.arrowRight),
                title: const Text('Mover a la derecha'),
                onTap: () => Navigator.of(ctx).pop('derecha'),
              ),
            if (_calidades.length > 1)
              ListTile(
                leading: Icon(LucideIcons.trash2, color: AppColors.error),
                title: Text('Quitar columna', style: TextStyle(color: AppColors.error)),
                subtitle: _totalCol(c) > 0 ? Text('Se borran sus ${_totalCol(c)} anotadas') : null,
                onTap: () => Navigator.of(ctx).pop('quitar'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || accion == null) return;
    switch (accion) {
      case 'editar':
        final editada = await _dialogoCalidad(titulo: 'Editar calidad', inicial: calidad);
        if (editada == null || _calidades.indexed.any((e) => e.$1 != c && e.$2.codigo == editada.codigo)) return;
        _snapshot();
        setState(() => _calidades[c] = editada);
      case 'izquierda' || 'derecha':
        final d = accion == 'izquierda' ? c - 1 : c + 1;
        _snapshot();
        setState(() {
          _calidades.insert(d, _calidades.removeAt(c));
          for (final fila in _celdas) {
            fila.insert(d, fila.removeAt(c));
          }
          _sel = null;
        });
      case 'quitar':
        _snapshot();
        setState(() {
          _calidades.removeAt(c);
          for (final fila in _celdas) {
            fila.removeAt(c);
          }
          _sel = null;
        });
    }
  }

  /// Diálogo de símbolo y nombre de una calidad (nueva o editada).
  Future<Calidad?> _dialogoCalidad({required String titulo, Calidad? inicial}) =>
      showDialog<Calidad>(context: context, builder: (_) => _CalidadDialog(titulo: titulo, inicial: inicial));

  Future<void> _editarNotas() async {
    final valor = await showTextInputDialog(
      context,
      title: 'Notas de la hoja',
      initial: _notas,
      hint: 'Ej. 3 javas rotas en la fila 7, el camión salió tarde',
      maxLines: 6,
    );
    if (valor == null) return;
    setState(() => _notas = valor);
    _marcar();
  }

  Future<void> _editarDato(String titulo, String actual, ValueChanged<String> onSave, {List<String> sugerencias = const []}) async {
    final valor = await showTextInputDialog(
      context,
      title: titulo,
      initial: actual,
      capitalization: TextCapitalization.words,
      suggestions: sugerencias,
    );
    if (valor == null) return;
    setState(() => onSave(valor));
    _marcar();
  }

  Future<void> _tomarFoto() async {
    final picked = await ImagePicker().pickImage(source: ImageSource.camera, imageQuality: 75, maxWidth: 1600);
    if (picked == null) return;
    final saved = await EvidenciaLocalDatasource().copyToEvidencias(picked.path);
    setState(() => _foto = saved.path);
    _marcar();
  }

  // ── Guardado ──

  Map<String, dynamic> _payload({int? despachoId}) => {
    // Enlace al despacho creado al cerrar la hoja (para su pantalla de detalle).
    'despacho_id': ?(despachoId ?? _despachoId),
    'numero_hoja': _guardada?.payload['numero_hoja'] ?? widget.numeroHoja,
    'placa': _placa.toUpperCase(),
    'comisionista': _comisionista,
    'envase': widget.plantilla.envase,
    'foto': ?_foto,
    'calidades': [
      for (final c in _calidades) {'codigo': c.codigo, 'nombre': c.nombre},
    ],
    'filas': [
      for (var f = 0; f < _celdas.length; f++)
        {
          'fila': f + 1,
          'calidades': {for (var c = 0; c < _calidades.length; c++) _calidades[c].codigo: _celdas[f][c]},
          'total': _totalFila(f),
          'cerrada': _cierre.cerrada(f),
        },
    ],
    'columnas': {for (var c = 0; c < _calidades.length; c++) _calidades[c].codigo: _totalCol(c)},
    'gran_total': _total,
  };

  bool get _tieneContenido =>
      _total > 0 || [_destino, _chofer, _placa, _comisionista, _notas].any((v) => v.isNotEmpty) || _foto != null;

  /// Guarda ahora lo pendiente (sin esperar el temporizador).
  Future<void> _guardarYa() async {
    _autoguardado?.cancel();
    if (!_dirty || _liquidada || (!_tieneContenido && _guardada == null)) return;
    await (_guardando ??= _persistir().whenComplete(() => _guardando = null));
  }

  Future<void> _persistir({String? estado, int? despachoId}) async {
    _autoguardado?.cancel();
    final now = DateTime.now().toIso8601String();
    final existing = _guardada;
    final planilla = Planilla(
      id: existing?.id,
      uuidLocal: existing?.uuidLocal ?? const Uuid().v4(),
      campanaId: widget.campanaId,
      cultivo: widget.cultivo,
      tipo: 'matricial',
      fecha: DateFormat('yyyy-MM-dd').format(_fecha),
      mercado: _destino,
      transportista: _chofer,
      notas: _notas.isEmpty ? null : _notas,
      totalUnidades: _total,
      estado: estado ?? existing?.estado ?? 'guardada',
      payload: _payload(despachoId: despachoId),
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
    );
    // La foto del estado se tomó arriba: lo que cambie mientras se escribe
    // en la base vuelve a marcar la hoja y se guarda en la siguiente vuelta.
    _dirty = false;
    final notifier = ref.read(planillasProvider.notifier);
    if (existing?.id != null) {
      await notifier.updatePlanilla(planilla);
      _guardada = planilla;
    } else {
      _guardada = await notifier.addPlanilla(planilla);
    }
    // Hoja ya enviada: el despacho sigue a la hoja mientras no se liquide.
    if (estado == null && _enviada && _despachoId != null) {
      final ok = await ref.read(cosechasProvider.notifier).actualizarDespachoDesdeHoja(
            widget.campanaId,
            _despachoId!,
            total: _total,
            conductor: _conductor,
            mercadoDestino: _destino,
            detalles: _detallesDespacho(),
          );
      if (!ok) _liquidada = true;
    }
    if (mounted) setState(() => _guardadoEn = DateTime.now());
  }

  Future<bool> _salir() async {
    await _guardarYa();
    return true;
  }

  String get _conductor => [_chofer, if (_placa.isNotEmpty) _placa.toUpperCase()].where((s) => s.isNotEmpty).join(' · ');

  /// Una fila por celda con javas, por columna y luego por fila: así las
  /// calidades conservan su orden en el despacho.
  List<Map<String, dynamic>> _detallesDespacho() => [
        for (var c = 0; c < _calidades.length; c++)
          for (var f = 0; f < _celdas.length; f++)
            if (_celdas[f][c] > 0)
              {'categoria': _calidades[c].nombre, 'simbolo': _calidades[c].codigo, 'posicion_fila': f + 1, 'cantidad_bultos': _celdas[f][c]},
      ];

  /// Cierra la hoja: revisa el resumen, crea el despacho "por liquidar" con
  /// el detalle por fila y calidad (RF-COS-10) y deja la hoja como enviada.
  /// Después se puede seguir corrigiendo hasta que llegue la liquidación.
  Future<void> _cerrarYEnviar() async {
    _deseleccionar();
    if (_total == 0) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('La hoja está vacía')));
      return;
    }
    while (true) {
      final accion = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        builder: (_) => _ResumenEnvio(
          total: _total,
          kilos: _kilos(_total),
          envase: _envase,
          filas: [for (var f = 0; f < _celdas.length; f++) if (_totalFila(f) > 0) f].length,
          calidades: [for (var c = 0; c < _calidades.length; c++) (_calidades[c], _totalCol(c))],
          destino: _destino,
          chofer: _chofer,
          placa: _placa.toUpperCase(),
          comisionista: _comisionista,
        ),
      );
      if (!mounted || accion == null || accion == 'revisar') return;
      if (accion == 'enviar') break;
      // Editar un dato desde el resumen y volver a mostrarlo.
      switch (accion) {
        case 'destino':
          await _editarDato('¿A qué mercado va?', _destino, (v) => _destino = v, sugerencias: _mercadosSugeridos);
        case 'chofer':
          await _editarDato('Chofer', _chofer, (v) => _chofer = v);
        case 'placa':
          await _editarDato('Placa del camión', _placa, (v) => _placa = v);
        case 'comisionista':
          await _editarDato('Comisionista', _comisionista, (v) => _comisionista = v);
      }
      if (!mounted) return;
    }

    setState(() {
      _saving = true;
      // Lo que se envía queda terminado: cambiarlo después es una corrección.
      for (var f = 0; f < _celdas.length; f++) {
        if (_totalFila(f) > 0) _cierre.cerrar(f);
      }
      _historial.clear();
      _dirty = true;
    });
    final messenger = ScaffoldMessenger.of(context);
    try {
      await _guardarYa();
      final despachoId = await ref
          .read(cosechasProvider.notifier)
          .addCosecha(
            widget.campanaId,
            tipoVenta: 'mercado',
            modoCosecha: 'matricial_filas',
            // Se liquida por java (precio × bultos), no por kilo.
            tipoCalculoVenta: 'por_unidad',
            unidadEmpaque: widget.plantilla.envase,
            cantidadUnidades: _total,
            totalBultos: _total,
            conductor: _conductor,
            mercadoDestino: _destino,
            fechaEnvio: DateTime(_fecha.year, _fecha.month, _fecha.day, DateTime.now().hour, DateTime.now().minute).toIso8601String(),
            detalles: _detallesDespacho(),
          );
      await _persistir(estado: 'enviada', despachoId: despachoId);
      ref.read(dashboardRefreshTrigger.notifier).update((s) => s + 1);
      HapticFeedback.mediumImpact();
      if (!mounted) return;
      setState(() => _saving = false);
      final compartir = await showModalBottomSheet<bool>(
        context: context,
        builder: (_) => _EnvioListo(total: _total, kilos: _kilos(_total), envase: _envase, destino: _destino),
      );
      if (compartir == true) await _abrirCompartir();
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Error: $e')));
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Vista previa de la hoja con diseño, para compartirla como imagen o PDF.
  Future<void> _abrirCompartir() async {
    await _guardarYa();
    if (!mounted) return;
    final campana = ref.read(campanaListProvider).campanas.where((c) => c.id == widget.campanaId).firstOrNull;
    final hoja = HojaEmbarque(
      numero: (_guardada?.payload['numero_hoja'] as int?) ?? widget.numeroHoja,
      cultivo: widget.cultivo,
      campana: campana?.nombre.replaceFirst(RegExp(r'^Campaña de\s+', caseSensitive: false), '') ?? '',
      fecha: _fecha,
      destino: _destino,
      chofer: _chofer,
      placa: _placa.toUpperCase(),
      comisionista: _comisionista,
      envase: _envase,
      notas: _notas,
      anotadoPor: ref.read(authProvider).user?.nombreCompleto ?? '',
      pesoEnvaseKg: widget.plantilla.pesoEnvaseKg,
      estado: _liquidada ? 'Liquidada' : (_enviada ? 'Enviada' : 'Borrador'),
      calidades: List.of(_calidades),
      celdas: [for (final f in _celdas) List.of(f)],
    );
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => CompartirHojaScreen(hoja: hoja, textoPlano: _textoPlano())),
    );
  }

  /// La hoja en texto para WhatsApp (tabla en bloque de código).
  String _textoPlano() {
    String pad(Object v, int w) => '$v'.padLeft(w);
    final cols = _calidades.map((c) => pad(c.codigo, 3)).join(' ');
    final b = StringBuffer()
      ..writeln('📋 *Hoja ${widget.numeroHoja} · ${DateFormat('EEEE d MMM', 'es').format(_fecha)}*')
      ..writeln(
        [
          if (_destino.isNotEmpty) 'Destino: $_destino',
          if (_chofer.isNotEmpty) 'Chofer: $_chofer',
          if (_placa.isNotEmpty) 'Placa: ${_placa.toUpperCase()}',
        ].join(' · '),
      )
      ..writeln('```')
      ..writeln('Fila $cols  Tot');
    for (var f = 0; f < _celdas.length; f++) {
      if (_totalFila(f) == 0) continue;
      final vals = _celdas[f].map((v) => pad(v == 0 ? '·' : v, 3)).join(' ');
      b.writeln('${pad(f + 1, 4)} $vals ${pad(_totalFila(f), 4)}');
    }
    b
      ..writeln('Tot. ${[for (var c = 0; c < _calidades.length; c++) pad(_totalCol(c), 3)].join(' ')} ${pad(_total, 4)}')
      ..writeln('```')
      ..write('*Total: $_total ${_envase}s*');
    return b.toString();
  }

  // ── Pantalla completa ──

  /// Solo la matriz y el teclado, de borde a borde, sin barras del sistema:
  /// para anotar en la cosecha sin distracciones.
  Future<void> _alternarPantallaCompleta() async {
    final activar = !_pantallaCompleta;
    await SystemChrome.setEnabledSystemUIMode(activar ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
    HapticFeedback.selectionClick();
    if (mounted) setState(() => _pantallaCompleta = activar);
  }

  // ── UI ──

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        // Atrás en pantalla completa solo sale de ella.
        if (_pantallaCompleta) return _alternarPantallaCompleta();
        final navigator = Navigator.of(context);
        if (await _salir()) navigator.pop(true);
      },
      child: _pantallaCompleta ? _vistaCompleta() : AgroBackground(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: _appBar(),
          body: GestureDetector(
            onTap: _deseleccionar,
            behavior: HitTestBehavior.translucent,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
              children: [
                _contexto(),
                if (_enviada) ...[const SizedBox(height: 12), _avisoEnviada()],
                const SizedBox(height: 14),
                if (!_liquidada) _barraAcciones(),
                const SizedBox(height: 10),
                _matriz(),
                const SizedBox(height: 14),
                PhotoPickerTile(
                  photo: _foto == null ? null : File(_foto!),
                  title: 'Foto de la carga',
                  hint: 'Precinto, estiba o la hoja de papel',
                  onPick: (_) => _tomarFoto(),
                ),
              ],
            ),
          ),
          bottomNavigationBar: _sel != null ? _teclado() : _pie(),
        ),
      ),
    );
  }

  PreferredSizeWidget _appBar() {
    final text = Theme.of(context).textTheme;
    return PreferredSize(
      preferredSize: const Size.fromHeight(80),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              GlassCircleButton(icon: LucideIcons.arrowLeft, tooltip: 'Volver', onPressed: () => Navigator.of(context).maybePop()),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('Hoja de anotación', style: text.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
                    Text('Hoja N.º ${widget.numeroHoja} · ${widget.cultivo}', style: text.bodySmall),
                    _estadoGuardado(),
                  ],
                ),
              ),
              GlassCircleButton(icon: LucideIcons.maximize, tooltip: 'Pantalla completa', onPressed: _alternarPantallaCompleta),
            ],
          ),
        ),
      ),
    );
  }

  Widget _contexto() {
    final text = Theme.of(context).textTheme;
    final fecha = toBeginningOfSentenceCase(DateFormat('EEEE d MMM', 'es').format(_fecha));
    return GlassCard(
      highlight: true,
      radius: 22,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'DESPACHO · ${widget.cultivo.toUpperCase()}',
            style: text.labelSmall?.copyWith(color: AppColors.accent, letterSpacing: 1.2, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          InkWell(
            onTap: _liquidada
                ? null
                : () async {
                    final d = await showDatePicker(context: context, initialDate: _fecha, firstDate: DateTime(2020), lastDate: DateTime.now());
                    if (d != null) {
                      setState(() => _fecha = d);
                      _marcar();
                    }
                  },
            child: Text('$fecha${_destino.isEmpty ? '' : ' · a $_destino'}', style: text.titleLarge),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _Dato(
                  icon: LucideIcons.store,
                  label: 'Destino',
                  value: _destino,
                  onTap: _liquidada ? null : () => _editarDato('Mercado de destino', _destino, (v) => _destino = v, sugerencias: _mercadosSugeridos),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _Dato(
                  icon: LucideIcons.handshake,
                  label: 'Comisionista',
                  value: _comisionista,
                  onTap: _liquidada ? null : () => _editarDato('Comisionista', _comisionista, (v) => _comisionista = v),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _Dato(
                  icon: LucideIcons.idCard,
                  label: 'Chofer',
                  value: _chofer,
                  onTap: _liquidada ? null : () => _editarDato('Chofer', _chofer, (v) => _chofer = v),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _Dato(
                  icon: LucideIcons.rectangleEllipsis,
                  label: 'Placa',
                  value: _placa.toUpperCase(),
                  onTap: _liquidada ? null : () => _editarDato('Placa del camión', _placa, (v) => _placa = v),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _Dato(icon: LucideIcons.stickyNote, label: 'Notas', value: _notas, onTap: _liquidada ? null : _editarNotas),
          if (_copiadoDe != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(LucideIcons.copy, size: 14, color: AppColors.textSubtle),
                const SizedBox(width: 6),
                Expanded(child: Text('Datos del camión copiados de la $_copiadoDe', style: text.labelSmall)),
                TextButton(onPressed: _borrarCopiados, child: const Text('Borrar')),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// "Guardado ✓" para que el anotador sepa que nada se pierde.
  Widget _estadoGuardado() {
    final text = Theme.of(context).textTheme.labelSmall;
    final (icono, mensaje, color) = _liquidada
        ? (LucideIcons.lock, 'Liquidada · solo lectura', AppColors.textSubtle)
        : _dirty
            ? (LucideIcons.refreshCw, 'Guardando…', AppColors.textSubtle)
            : _guardadoEn != null || _guardada != null
                ? (LucideIcons.circleCheck, 'Guardado en el teléfono', AppColors.accent)
                : (LucideIcons.notebookPen, 'Se guarda sola mientras anotas', AppColors.textSubtle);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icono, size: 12, color: color),
        const SizedBox(width: 4),
        Flexible(child: Text(mensaje, maxLines: 1, overflow: TextOverflow.ellipsis, style: text?.copyWith(color: color, fontSize: 10.5))),
      ],
    );
  }

  /// Pantalla completa: barra mínima, matriz grande y teclado.
  Widget _vistaCompleta() {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        bottom: false,
        child: GestureDetector(
          onTap: _deseleccionar,
          behavior: HitTestBehavior.translucent,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('Hoja N.º ${widget.numeroHoja} · ${widget.cultivo}', style: text.titleSmall?.copyWith(fontWeight: FontWeight.w800)),
                          _estadoGuardado(),
                        ],
                      ),
                    ),
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: '$_total', style: AppTheme.display(fontSize: 24, color: AppColors.accent)),
                          TextSpan(text: ' ${_envase}s', style: text.labelMedium),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (!_liquidada) ...[
                      IconButton(onPressed: _historial.isEmpty ? null : _deshacer, icon: const Icon(LucideIcons.undo2), tooltip: 'Deshacer'),
                      IconButton(onPressed: _agregarFila, icon: const Icon(LucideIcons.plus), tooltip: 'Agregar fila'),
                    ],
                    IconButton(onPressed: _alternarPantallaCompleta, icon: const Icon(LucideIcons.minimize), tooltip: 'Salir de pantalla completa'),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 12),
                  children: [_matriz(grande: true)],
                ),
              ),
            ],
          ),
        ),
      ),
      bottomNavigationBar: _sel != null ? _teclado() : _totalesCompactos(),
    );
  }

  /// Totales por calidad en una línea (pantalla completa, sin teclado abierto).
  Widget _totalesCompactos() {
    final text = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
        color: AppColors.palette.navBackground,
        border: Border(top: BorderSide(color: AppColors.cardBorder)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 30,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              if (_kilos(_total) != null)
                Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: AppColors.accent.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(999)),
                  child: Text(_kilos(_total)!, style: AppTheme.display(fontSize: 13, color: AppColors.accent)),
                ),
              for (var c = 0; c < _calidades.length; c++)
                Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: AppColors.accentSoft, borderRadius: BorderRadius.circular(999)),
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: '${_calidades[c].codigo}: ', style: text.labelSmall),
                        TextSpan(text: '${_totalCol(c)}', style: AppTheme.display(fontSize: 13, color: AppColors.text)),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _avisoEnviada() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: AppColors.accent.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(16)),
      child: Row(
        children: [
          Icon(LucideIcons.circleCheckBig, color: AppColors.accent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              _liquidada
                  ? 'El despacho ya se liquidó: la hoja queda como registro y no se puede editar.'
                  : 'Hoja enviada: el despacho está en Cosechas. Puedes corregirla hasta que llegue la liquidación; los cambios pasan al despacho.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.text),
            ),
          ),
        ],
      ),
    );
  }

  Widget _barraAcciones() {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _BotonBarra(icon: LucideIcons.plus, label: 'Fila', onTap: _agregarFila),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _BotonBarra(icon: LucideIcons.columns3, label: 'Calidad', onTap: _agregarCalidad),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _BotonBarra(icon: LucideIcons.undo2, label: 'Deshacer', onTap: _historial.isEmpty ? null : _deshacer),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'Al pasar a la fila siguiente, la anterior se cierra con ✓. Mantén presionada una calidad o el número de fila para más opciones.',
          style: Theme.of(context).textTheme.labelSmall,
          textAlign: TextAlign.center,
        ),
      ],
    );
  }

  Widget _matriz({bool grande = false}) {
    final text = Theme.of(context).textTheme;
    const anchoFila = 34.0;
    const anchoTotal = 48.0;
    final alto = grande ? 48.0 : 40.0;

    return GlassCard(
      radius: grande ? 16 : 20,
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 8),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Las calidades reparten el ancho disponible (mínimo 40 por celda;
          // si no entran, la tabla se desliza a los lados).
          final libre = constraints.maxWidth - anchoFila - anchoTotal;
          final anchoCelda = (libre / _calidades.length).clamp(40.0, 80.0);
          final anchoTabla = anchoFila + anchoTotal + anchoCelda * _calidades.length;

          final tabla = SizedBox(
            width: anchoTabla,
            child: Column(
              children: [
                Row(
                  children: [
                    SizedBox(
                      width: anchoFila,
                      child: Text('Fila', textAlign: TextAlign.center, style: text.labelSmall),
                    ),
                    for (final (i, c) in _calidades.indexed)
                      GestureDetector(
                        onLongPress: () => _opcionesCalidad(i),
                        child: SizedBox(
                          width: anchoCelda,
                          child: Column(
                            children: [
                              Text(c.codigo, style: AppTheme.display(fontSize: 15, color: AppColors.accent)),
                              Text(c.nombre, style: text.labelSmall?.copyWith(fontSize: 9), maxLines: 1, overflow: TextOverflow.ellipsis),
                            ],
                          ),
                        ),
                      ),
                    SizedBox(
                      width: anchoTotal,
                      child: Text('Total', textAlign: TextAlign.center, style: text.labelSmall),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                for (var f = 0; f < _celdas.length; f++) _filaWidget(f, anchoFila, anchoCelda, anchoTotal, alto),
              ],
            ),
          );

          return anchoTabla > constraints.maxWidth ? SingleChildScrollView(scrollDirection: Axis.horizontal, child: tabla) : tabla;
        },
      ),
    );
  }

  Widget _filaWidget(int f, double anchoFila, double anchoCelda, double anchoTotal, double alto) {
    // El total por fila es libre (depende del camión): solo ayuda a revisar el orden.
    final total = _totalFila(f);
    final bloqueada = !_cierre.editable(f);
    final corrigiendo = _cierre.corrigiendo == f;
    final activa = _sel?.$1 == f;
    return Container(
      margin: const EdgeInsets.only(bottom: 4),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: corrigiendo
            ? AppColors.warning.withValues(alpha: 0.16)
            : bloqueada
                ? AppColors.accent.withValues(alpha: 0.10)
                : null,
      ),
      child: Row(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: bloqueada ? () => _seleccionar(f, 0) : null,
            onLongPress: () => _opcionesFila(f),
            child: SizedBox(
              key: ValueKey('fila-$f-${corrigiendo ? 'corrigiendo' : bloqueada ? 'cerrada' : 'abierta'}'),
              width: anchoFila,
              height: alto,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    (f + 1).toString().padLeft(2, '0'),
                    style: AppTheme.display(
                      fontSize: 13,
                      color: corrigiendo ? AppColors.warning : bloqueada || activa ? AppColors.accent : AppColors.textMuted,
                    ),
                  ),
                  if (corrigiendo)
                    Icon(LucideIcons.pencil, size: 13, color: AppColors.warning, semanticLabel: 'corrigiendo')
                  else if (bloqueada)
                    Icon(LucideIcons.circleCheckBig, size: 14, color: AppColors.accent, semanticLabel: 'cerrada'),
                ],
              ),
            ),
          ),
          for (var c = 0; c < _calidades.length; c++)
            SizedBox(
              width: anchoCelda,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: _Celda(valor: _celdas[f][c], seleccionada: _sel == (f, c), alto: alto, bloqueada: bloqueada, onTap: () => _seleccionar(f, c)),
              ),
            ),
          SizedBox(
            width: anchoTotal,
            child: Container(
              height: alto,
              margin: const EdgeInsets.only(left: 4),
              alignment: Alignment.center,
              decoration: BoxDecoration(color: AppColors.accent.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(10)),
              child: Text(total == 0 ? '–' : '$total', style: AppTheme.display(fontSize: 15, color: AppColors.text)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _pie() {
    final text = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: BoxDecoration(
        color: AppColors.palette.navBackground,
        border: Border(top: BorderSide(color: AppColors.cardBorder)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 30,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _calidades.length,
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (_, c) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: AppColors.accentSoft, borderRadius: BorderRadius.circular(999)),
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: '${_calidades[c].codigo}: ', style: text.labelSmall),
                        TextSpan(
                          text: '${_totalCol(c)}',
                          style: AppTheme.display(fontSize: 13, color: AppColors.text),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('TOTAL DE LA CARGA', style: text.labelSmall?.copyWith(letterSpacing: 1.1, fontWeight: FontWeight.w700)),
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: '$_total',
                            style: AppTheme.display(fontSize: 26, color: AppColors.accent),
                          ),
                          TextSpan(text: ' ${_envase}s', style: text.labelMedium),
                        ],
                      ),
                    ),
                    Text(
                      _kilos(_total) ?? 'Pon el peso por $_envase en Plantillas para ver los kilos',
                      style: text.labelSmall?.copyWith(color: _kilos(_total) == null ? AppColors.textSubtle : AppColors.textMuted),
                    ),
                  ],
                ),
                const Spacer(),
                GlassCircleButton(icon: LucideIcons.share2, tooltip: 'Compartir hoja', size: 50, onPressed: _abrirCompartir),
              ],
            ),
            if (!_enviada) ...[
              const SizedBox(height: 10),
              AgroActionButton(
                label: _saving ? 'Enviando…' : 'Revisar y enviar despacho',
                icon: LucideIcons.circleCheckBig,
                primary: true,
                height: 54,
                onPressed: _saving ? () {} : _cerrarYEnviar,
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Teclado numérico grande para llenar celdas sin el teclado del sistema.
  Widget _teclado() {
    final text = Theme.of(context).textTheme;
    final (f, c) = _sel!;
    Widget tecla(Widget child, VoidCallback onTap, {bool accent = false, int flex = 1}) => Expanded(
      flex: flex,
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Material(
          color: accent ? AppColors.accent : AppColors.accentSoft,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () {
              HapticFeedback.lightImpact();
              onTap();
            },
            child: SizedBox(height: 52, child: Center(child: child)),
          ),
        ),
      ),
    );
    Widget numero(int d) => tecla(Text('$d', style: AppTheme.display(fontSize: 22, color: AppColors.text)), () => _digito(d));

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
      decoration: BoxDecoration(
        color: AppColors.palette.navBackground,
        border: Border(top: BorderSide(color: AppColors.cardBorderStrong)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${_cierre.corrigiendo == f ? 'Corrigiendo fila' : 'Fila'} ${f + 1} · ${_calidades[c].codigo} ${_calidades[c].nombre}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.titleSmall?.copyWith(color: _cierre.corrigiendo == f ? AppColors.warning : null),
                    ),
                  ),
                  Text('${_celdas[f][c]}', style: AppTheme.display(fontSize: 22, color: AppColors.accent)),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                numero(1),
                numero(2),
                numero(3),
                tecla(Icon(LucideIcons.delete, color: AppColors.textMuted), _borrarDigito),
              ],
            ),
            Row(
              children: [
                numero(4),
                numero(5),
                numero(6),
                tecla(Text('−1', style: AppTheme.display(fontSize: 18, color: AppColors.text)), () {
                  _setCelda(_celdas[f][c] - 1);
                  _escribiendo = false;
                }),
              ],
            ),
            Row(
              children: [
                numero(7),
                numero(8),
                numero(9),
                tecla(Text('+1', style: AppTheme.display(fontSize: 18, color: AppColors.text)), () {
                  _setCelda(_celdas[f][c] + 1);
                  _escribiendo = false;
                }),
              ],
            ),
            Row(
              children: [
                tecla(Text('Listo', style: text.labelLarge), _deseleccionar),
                numero(0),
                tecla(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        c == _calidades.length - 1 ? 'Cerrar fila' : 'Siguiente',
                        style: text.labelLarge?.copyWith(color: AppColors.onAccent, fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(width: 4),
                      Icon(c == _calidades.length - 1 ? LucideIcons.check : LucideIcons.arrowRight, color: AppColors.onAccent, size: 18),
                    ],
                  ),
                  _siguiente,
                  accent: true,
                  flex: 2,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════
//  Piezas
// ═══════════════════════════════════════════════

/// Se tocó una fila terminada: muestra lo anotado y pregunta si corregir.
class _FilaCerrada extends StatelessWidget {
  final int numero;
  final int total;
  final String envase;
  final List<(String, int)> valores;

  const _FilaCerrada({required this.numero, required this.total, required this.envase, required this.valores});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(LucideIcons.lock, color: AppColors.accent),
                const SizedBox(width: 10),
                Expanded(child: Text('La fila $numero ya está cerrada', style: text.titleMedium)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '${valores.where((v) => v.$2 > 0).map((v) => '${v.$1}: ${v.$2}').join(' · ')}\nTotal: $total ${envase}s',
              style: text.bodyMedium,
            ),
            const SizedBox(height: 16),
            AgroActionButton(
              label: 'No tocar, seguir anotando',
              icon: LucideIcons.check,
              primary: true,
              height: 52,
              onPressed: () => Navigator.of(context).pop(false),
            ),
            const SizedBox(height: 8),
            AgroActionButton(
              label: 'Corregir la fila $numero',
              icon: LucideIcons.pencil,
              height: 48,
              onPressed: () => Navigator.of(context).pop(true),
            ),
          ],
        ),
      ),
    );
  }
}

class _Celda extends StatelessWidget {
  final int valor;
  final bool seleccionada;
  final double alto;

  /// Fila cerrada: se lee, pero no se escribe encima.
  final bool bloqueada;
  final VoidCallback onTap;

  const _Celda({required this.valor, required this.seleccionada, required this.onTap, this.alto = 40, this.bloqueada = false});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        height: alto,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: bloqueada
              ? Colors.transparent
              : seleccionada
              ? AppColors.accent.withValues(alpha: 0.22)
              : (valor > 0 ? AppColors.accentSoft : AppColors.track.withValues(alpha: AppColors.palette.isDark ? 0.25 : 0.45)),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: seleccionada ? AppColors.accent : Colors.transparent, width: 1.5),
        ),
        child: Text(valor == 0 ? '' : '$valor', style: AppTheme.display(fontSize: 15, color: AppColors.text)),
      ),
    );
  }
}

class _Dato extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final VoidCallback? onTap;

  const _Dato({required this.icon, required this.label, required this.value, this.onTap});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Material(
      color: AppColors.accentSoft,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              Icon(icon, size: 18, color: AppColors.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: text.labelSmall?.copyWith(fontSize: 10)),
                    Text(
                      value.isEmpty ? 'Agregar' : value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.labelLarge?.copyWith(color: value.isEmpty ? AppColors.textSubtle : AppColors.text),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BotonBarra extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  const _BotonBarra({required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Material(
        color: AppColors.accentSoft,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: SizedBox(
            height: 46,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 19, color: AppColors.accent),
                const SizedBox(width: 6),
                Text(label, style: Theme.of(context).textTheme.labelLarge),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Símbolo y nombre de una calidad. Es dueño de sus controladores para no
/// usarlos ya liberados mientras se cierra.
class _CalidadDialog extends StatefulWidget {
  final String titulo;
  final Calidad? inicial;

  const _CalidadDialog({required this.titulo, this.inicial});

  @override
  State<_CalidadDialog> createState() => _CalidadDialogState();
}

class _CalidadDialogState extends State<_CalidadDialog> {
  late final _codigo = TextEditingController(text: widget.inicial?.codigo);
  late final _nombre = TextEditingController(text: widget.inicial?.nombre);

  @override
  void dispose() {
    _codigo.dispose();
    _nombre.dispose();
    super.dispose();
  }

  void _aceptar() {
    final codigo = _codigo.text.trim().toUpperCase();
    final nombre = _nombre.text.trim();
    Navigator.of(context).pop(codigo.isEmpty ? null : (codigo: codigo, nombre: nombre.isEmpty ? codigo : nombre));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.titulo),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _codigo,
            autofocus: true,
            maxLength: 3,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(labelText: 'Símbolo (ej. V)'),
          ),
          TextField(
            controller: _nombre,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Nombre (ej. Verdes)'),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
        TextButton(onPressed: _aceptar, child: Text(widget.inicial == null ? 'Agregar' : 'Guardar')),
      ],
    );
  }
}

/// Resumen antes de enviar: total, calidades y datos del camión, con acceso
/// rápido a corregir cada dato.
class _ResumenEnvio extends StatelessWidget {
  final int total;
  final String? kilos;
  final String envase;
  final int filas;
  final List<(Calidad, int)> calidades;
  final String destino;
  final String chofer;
  final String placa;
  final String comisionista;

  const _ResumenEnvio({
    required this.total,
    required this.kilos,
    required this.envase,
    required this.filas,
    required this.calidades,
    required this.destino,
    required this.chofer,
    required this.placa,
    required this.comisionista,
  });

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget dato(String clave, IconData icon, String label, String valor, {bool obligatorio = false}) => ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(icon, color: valor.isEmpty && obligatorio ? AppColors.warning : AppColors.accent),
          title: Text(label, style: text.labelSmall),
          subtitle: Text(
            valor.isEmpty ? (obligatorio ? 'Falta: toca para agregar' : 'Opcional') : valor,
            style: text.titleSmall?.copyWith(color: valor.isEmpty ? (obligatorio ? AppColors.warning : AppColors.textSubtle) : AppColors.text),
          ),
          trailing: const Icon(LucideIcons.pencil, size: 18),
          onTap: () => Navigator.of(context).pop(clave),
        );

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Revisar y enviar', style: text.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text('$total', style: AppTheme.display(fontSize: 40, color: AppColors.accent)),
                const SizedBox(width: 6),
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '${envase}s en $filas fila${filas == 1 ? '' : 's'}${kilos == null ? '' : ' · $kilos'}',
                    style: text.bodyMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (c, n) in calidades)
                  if (n > 0)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(color: AppColors.accentSoft, borderRadius: BorderRadius.circular(999)),
                      child: Text('${c.codigo} ${c.nombre}: $n', style: text.labelMedium),
                    ),
              ],
            ),
            const SizedBox(height: 10),
            dato('destino', LucideIcons.store, 'Destino', destino, obligatorio: true),
            dato('chofer', LucideIcons.idCard, 'Chofer', chofer),
            dato('placa', LucideIcons.rectangleEllipsis, 'Placa', placa),
            dato('comisionista', LucideIcons.handshake, 'Comisionista', comisionista),
            const SizedBox(height: 6),
            Text('Se creará el despacho "por liquidar". Podrás corregir la hoja hasta que llegue la liquidación.', style: text.bodySmall),
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: AgroActionButton(label: 'Revisar hoja', icon: LucideIcons.grid3x3, onPressed: () => Navigator.of(context).pop('revisar')),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: AgroActionButton(
                    label: 'Enviar',
                    icon: LucideIcons.truck,
                    primary: true,
                    onPressed: () => Navigator.of(context).pop(destino.isEmpty ? 'destino' : 'enviar'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Confirmación del envío, con atajo para compartir la hoja.
class _EnvioListo extends StatelessWidget {
  final int total;
  final String? kilos;
  final String envase;
  final String destino;

  const _EnvioListo({required this.total, required this.kilos, required this.envase, required this.destino});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(LucideIcons.circleCheckBig, size: 48, color: AppColors.accent),
            const SizedBox(height: 8),
            Text('Despacho registrado', style: text.titleLarge?.copyWith(fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            Text(
              '$total ${envase}s${kilos == null ? '' : ' ($kilos)'} a $destino · ya está en Cosechas por liquidar',
              style: text.bodyMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            AgroActionButton(
              label: 'Compartir hoja (imagen o PDF)',
              icon: LucideIcons.share2,
              primary: true,
              onPressed: () => Navigator.of(context).pop(true),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Listo')),
          ],
        ),
      ),
    );
  }
}

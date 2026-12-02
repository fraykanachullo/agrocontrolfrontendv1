import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:share_plus/share_plus.dart';
import '../../../../core/backup/respaldo_nube.dart';
import '../../../../core/backup/respaldo_service.dart';
import '../../../../core/providers/app_providers.dart';
import '../../../../core/providers/despacho_aviso_provider.dart';
import '../../../../core/providers/topo_provider.dart';
import '../../../../core/providers/ultimo_respaldo_provider.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_theme.dart';
import '../../../../core/theme/theme_mode_provider.dart';
import '../../../../core/widgets/form_pieces.dart';
import '../../../../core/widgets/glass.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

final _numero = NumberFormat('#,##0.##', 'es_419');

final _versionProvider = FutureProvider<String>((ref) async => (await PackageInfo.fromPlatform()).version);

/// "hace 5 min", "ayer", "el 12/10"… para la última sincronización.
String haceCuanto(DateTime t, [DateTime? ahora]) {
  final d = (ahora ?? DateTime.now()).difference(t);
  if (d.inMinutes < 1) return 'hace un momento';
  if (d.inMinutes < 60) return 'hace ${d.inMinutes} min';
  if (d.inHours < 24) return 'hace ${d.inHours} h';
  if (d.inDays == 1) return 'ayer';
  return 'el ${DateFormat('dd/MM').format(t)}';
}

/// Perfil: datos de la cuenta, sincronización, preferencias y salida.
/// Solo muestra lo que la app de verdad hace.
class PerfilScreen extends ConsumerStatefulWidget {
  const PerfilScreen({super.key});

  @override
  ConsumerState<PerfilScreen> createState() => _PerfilScreenState();
}

class _PerfilScreenState extends ConsumerState<PerfilScreen> {
  bool _syncing = false;
  bool _respaldando = false;

  Future<void> _guardarRespaldo() async {
    if (_respaldando) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _respaldando = true);
    try {
      final zip = await RespaldoService().exportar();
      final r = await SharePlus.instance.share(ShareParams(
        files: [XFile(zip.path, mimeType: 'application/zip')],
        subject: 'Respaldo de AgroControl',
        text: 'Respaldo de AgroControl. Guárdalo en tu Drive, correo o WhatsApp.',
      ));
      if (r.status == ShareResultStatus.success) {
        await ref.read(ultimoRespaldoProvider.notifier).marcar(DateTime.now());
        messenger.showSnackBar(const SnackBar(content: Text('Respaldo guardado')));
      }
    } catch (_) {
      messenger.showSnackBar(const SnackBar(content: Text('No se pudo armar el respaldo')));
    } finally {
      if (mounted) setState(() => _respaldando = false);
    }
  }

  Future<void> _subirANube() async {
    if (_respaldando) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _respaldando = true);
    try {
      await ref.read(ultimoRespaldoNubeProvider.notifier).subirAhora();
      messenger.showSnackBar(const SnackBar(content: Text('Respaldo guardado en la nube')));
    } on RespaldoInvalido catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.mensaje)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(mapError(e))));
    } finally {
      if (mounted) setState(() => _respaldando = false);
    }
  }

  Future<void> _restaurarDeNube() async {
    if (_respaldando) return;
    final messenger = ScaffoldMessenger.of(context);
    final nube = ref.read(respaldoNubeProvider);
    setState(() => _respaldando = true);
    File? zip;
    try {
      final copias = await nube.listar();
      if (!mounted) return;
      if (copias.isEmpty) {
        messenger.showSnackBar(const SnackBar(content: Text('Aún no tienes respaldos en la nube')));
        return;
      }
      final copia = await showModalBottomSheet<CopiaNube>(
        context: context,
        builder: (ctx) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final c in copias)
                ListTile(
                  leading: Icon(LucideIcons.cloudDownload, color: AppColors.accent),
                  title: Text(DateFormat("EEEE d MMM, HH:mm", 'es').format(c.fecha)),
                  subtitle: Text('${_numero.format(c.bytes / 1048576)} MB'),
                  onTap: () => Navigator.of(ctx).pop(c),
                ),
            ],
          ),
        ),
      );
      if (copia == null || !mounted) return;
      zip = await nube.bajar(copia);
    } on RespaldoInvalido catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.mensaje)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(mapError(e))));
    } finally {
      if (mounted) setState(() => _respaldando = false);
    }
    if (zip != null && mounted) await _confirmarYRestaurar(zip);
  }

  Future<void> _restaurarRespaldo() async {
    if (_respaldando) return;
    final elegido = await FilePicker.platform.pickFiles(type: FileType.any);
    final ruta = elegido?.files.single.path;
    if (ruta == null || !mounted) return;
    await _confirmarYRestaurar(File(ruta));
  }

  Future<void> _confirmarYRestaurar(File archivo) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Restaurar respaldo'),
        content: const Text(
          'Todo lo que hay ahora en este teléfono se reemplaza por lo del respaldo: '
          'campañas, cuaderno, despachos y fotos. ¿Continuar?',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancelar')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Restaurar')),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _respaldando = true);
    try {
      await RespaldoService().restaurar(archivo);
      await ref.read(campanaListProvider.notifier).loadCampanas();
      ref.invalidate(terrenosProvider);
      await ref.read(syncManagerProvider).refreshPendingCount();
      messenger.showSnackBar(const SnackBar(content: Text('Respaldo restaurado')));
      if (mounted) context.go('/campanas');
    } on RespaldoInvalido catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(e.mensaje)));
    } catch (_) {
      messenger.showSnackBar(const SnackBar(content: Text('No se pudo restaurar el respaldo')));
    } finally {
      if (mounted) setState(() => _respaldando = false);
    }
  }

  Future<void> _sincronizar() async {
    if (_syncing) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _syncing = true);
    try {
      final manager = ref.read(syncManagerProvider);
      final resultado = await manager.sincronizarTodo();
      messenger.showSnackBar(SnackBar(
        content: Text(resultado.mensaje),
        duration: Duration(seconds: resultado.todoBien ? 3 : 6),
      ));
    } catch (_) {
      messenger.showSnackBar(const SnackBar(content: Text('Sin conexión: se sincronizará luego')));
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _cerrarSesion() async {
    final pendientes = ref.read(syncPendingCountProvider).value ?? 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cerrar sesión'),
        content: Text(
          pendientes == 0
              ? '¿Salir de tu cuenta en este teléfono?'
              : 'Tienes $pendientes cambio${pendientes == 1 ? '' : 's'} sin subir al servidor. '
                  'Se quedan guardados en el teléfono. ¿Salir igual?',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Cancelar')),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Cerrar sesión', style: TextStyle(color: AppColors.error)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(authProvider.notifier).logout();
    if (mounted) context.go('/login');
  }

  Future<void> _elegirDiasAviso() async {
    final actual = ref.read(diasAvisoDespachoProvider);
    final elegido = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Avisar si un despacho no llega al mercado en…', style: Theme.of(ctx).textTheme.titleSmall),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final d in opcionesDiasAviso)
                    MiniChip(label: '$d días', large: true, selected: d == actual, onTap: () => Navigator.of(ctx).pop(d)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (elegido != null) await ref.read(diasAvisoDespachoProvider.notifier).set(elegido);
  }

  Future<void> _editarTopo() async {
    final texto = await showTextInputDialog(
      context,
      title: 'Tamaño del topo en tu zona',
      initial: ref.read(m2PorTopoProvider).toStringAsFixed(0),
      suffix: 'm²',
      help: 'Sirve para comparar terrenos medidos en topos y en hectáreas.',
      confirmLabel: 'Guardar',
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
    );
    final valor = double.tryParse((texto ?? '').replaceAll(',', '.'));
    if (valor != null && valor > 0) await ref.read(m2PorTopoProvider.notifier).set(valor);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final user = ref.watch(authProvider).user;
    final pendientes = ref.watch(syncPendingCountProvider).value ?? 0;
    final campanas = ref.watch(campanaListProvider).campanas;
    final activas = campanas.where((c) => !c.isClosed).length;
    final terrenos = ref.watch(terrenosProvider).value ?? const [];
    final m2PorTopo = ref.watch(m2PorTopoProvider);
    final hectareas = terrenos.fold<double>(0, (t, e) => t + aHectareas(e.area, e.unidad, m2PorTopo));
    final ultimaSync = ref.watch(ultimaSyncProvider);
    final version = ref.watch(_versionProvider).value;
    final modo = ref.watch(themeModeProvider);
    final ultimoRespaldo = ref.watch(ultimoRespaldoProvider);
    final ultimoNube = ref.watch(ultimoRespaldoNubeProvider);

    return AgroBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: PreferredSize(
          preferredSize: const Size.fromHeight(68),
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  GlassCircleButton(icon: LucideIcons.arrowLeft, tooltip: 'Volver', onPressed: () => Navigator.of(context).maybePop()),
                  const SizedBox(width: 12),
                  Text('Perfil', style: text.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
                ],
              ),
            ),
          ),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
          children: [
            GlassCard(
              highlight: true,
              radius: 24,
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Row(
                    children: [
                      Container(
                        width: 60,
                        height: 60,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(gradient: AppColors.ctaGradient, shape: BoxShape.circle),
                        child: Text(user?.initials ?? '?', style: text.titleLarge?.copyWith(color: AppColors.onAccent, fontWeight: FontWeight.w800)),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(user?.nombreCompleto ?? 'Agricultor', style: text.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
                            Text(user?.email ?? '', style: text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                            const SizedBox(height: 6),
                            _Pill(
                              icon: (user?.isPremium ?? false) ? LucideIcons.award : LucideIcons.leaf,
                              label: (user?.isPremium ?? false) ? 'Plan Premium' : 'Plan Gratuito',
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Divider(height: 1, color: AppColors.cardBorder),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      _Cifra(valor: '${campanas.length}', etiqueta: campanas.length == 1 ? 'campaña' : 'campañas'),
                      _Cifra(valor: '${terrenos.length}', etiqueta: terrenos.length == 1 ? 'terreno' : 'terrenos'),
                      _Cifra(valor: _numero.format(hectareas), etiqueta: 'ha en total'),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),
            const SectionHeader(title: 'Tu campo'),
            _Group(children: [
              _Tile(
                icon: LucideIcons.leaf,
                title: 'Mis campañas',
                subtitle: '$activas activa${activas == 1 ? '' : 's'}',
                onTap: () => context.go('/campanas'),
              ),
              _Tile(
                icon: LucideIcons.mountain,
                title: 'Mis terrenos',
                onTap: () => context.push('/terrenos'),
              ),
              _Tile(
                icon: LucideIcons.grid3x3,
                title: 'Plantillas de cultivo',
                subtitle: 'Calidades, filas y envase de la hoja',
                onTap: () => context.push('/plantillas'),
              ),
            ]),
            const SizedBox(height: 22),
            const SectionHeader(title: 'Sincronización'),
            _Group(children: [
              _Tile(
                icon: pendientes > 0
                    ? LucideIcons.cloudUpload
                    : (ultimaSync == null ? LucideIcons.cloudOff : LucideIcons.cloudCheck),
                iconColor: pendientes > 0 || ultimaSync == null ? AppColors.warning : AppColors.accent,
                title: pendientes > 0
                    ? '$pendientes cambio${pendientes == 1 ? '' : 's'} por subir'
                    : (ultimaSync == null ? 'Aún sin conectar al servidor' : 'Al día con el servidor'),
                subtitle: ultimaSync == null ? 'Se guarda primero en el teléfono' : 'Última vez ${haceCuanto(ultimaSync)}',
                trailing: _syncing
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text('Sincronizar', style: text.labelMedium?.copyWith(color: AppColors.accent, fontWeight: FontWeight.w700)),
                onTap: _sincronizar,
              ),
            ]),
            const SizedBox(height: 22),
            const SectionHeader(title: 'Respaldo'),
            _Group(children: [
              _Tile(
                icon: LucideIcons.cloudUpload,
                iconColor: ultimoNube == null ? AppColors.warning : null,
                title: 'Respaldar en la nube',
                subtitle: ultimoNube == null
                    ? 'Se sube solo una vez al día con Wi-Fi. Toca para hacerlo ahora'
                    : 'Último ${haceCuanto(ultimoNube)} · se sube solo una vez al día',
                onTap: _subirANube,
              ),
              _Tile(
                icon: LucideIcons.cloudDownload,
                title: 'Restaurar de la nube',
                subtitle: 'Elige una de tus últimas copias',
                onTap: _restaurarDeNube,
              ),
              _Tile(
                icon: LucideIcons.download,
                iconColor: ultimoRespaldo == null ? AppColors.warning : null,
                title: 'Guardar respaldo',
                subtitle: ultimoRespaldo == null
                    ? 'Aún no guardas ninguno: tus datos solo están en este teléfono'
                    : 'Último ${haceCuanto(ultimoRespaldo)} · campañas, cuaderno y fotos',
                trailing: _respaldando
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : null,
                onTap: _guardarRespaldo,
              ),
              _Tile(
                icon: LucideIcons.archiveRestore,
                title: 'Restaurar respaldo',
                subtitle: 'Recupera tus datos en un teléfono nuevo',
                onTap: _restaurarRespaldo,
              ),
            ]),
            const SizedBox(height: 22),
            const SectionHeader(title: 'Preferencias'),
            _Group(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Apariencia', style: text.titleSmall),
                    const SizedBox(height: 10),
                    OptionTiles<ThemeMode>(
                      options: const [
                        (ThemeMode.light, 'Claro', LucideIcons.sun),
                        (ThemeMode.dark, 'Oscuro', LucideIcons.moon),
                        (ThemeMode.system, 'Del teléfono', LucideIcons.smartphone),
                      ],
                      selected: modo,
                      onSelected: (m) => ref.read(themeModeProvider.notifier).set(m),
                    ),
                  ],
                ),
              ),
              _Tile(
                icon: LucideIcons.truck,
                title: 'Avisar despacho demorado',
                subtitle: 'Si no llega al mercado en ${ref.watch(diasAvisoDespachoProvider)} días',
                onTap: _elegirDiasAviso,
              ),
              _Tile(
                icon: LucideIcons.landPlot,
                title: 'Tamaño del topo',
                subtitle: '1 topo = ${_numero.format(m2PorTopo)} m² en tu zona',
                onTap: _editarTopo,
              ),
            ]),
            const SizedBox(height: 28),
            _CerrarSesionButton(onPressed: _cerrarSesion),
            if (version != null) ...[
              const SizedBox(height: 16),
              Center(child: Text('AgroControl $version', style: text.bodySmall?.copyWith(color: AppColors.textSubtle))),
            ],
          ],
        ),
      ),
    );
  }
}

class _Cifra extends StatelessWidget {
  final String valor;
  final String etiqueta;

  const _Cifra({required this.valor, required this.etiqueta});

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(valor, style: AppTheme.display(fontSize: 20, color: AppColors.text)),
          Text(etiqueta, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

/// Salir es destructivo: va en rojo suave, no en el menta de las acciones.
class _CerrarSesionButton extends StatelessWidget {
  final VoidCallback onPressed;

  const _CerrarSesionButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final color = AppColors.error;
    final shape = BorderRadius.circular(16);
    return Material(
      color: color.withValues(alpha: 0.08),
      borderRadius: shape,
      child: InkWell(
        borderRadius: shape,
        onTap: onPressed,
        child: Container(
          height: 52,
          decoration: BoxDecoration(borderRadius: shape, border: Border.all(color: color.withValues(alpha: 0.4))),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(LucideIcons.logOut, size: 20, color: color),
              const SizedBox(width: 10),
              Text('Cerrar sesión', style: Theme.of(context).textTheme.titleSmall?.copyWith(color: color, fontWeight: FontWeight.w700)),
            ],
          ),
        ),
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  final IconData icon;
  final String label;

  const _Pill({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(color: AppColors.accentSoft, borderRadius: BorderRadius.circular(999)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: AppColors.accent),
          const SizedBox(width: 4),
          Text(label, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: AppColors.accent, fontWeight: FontWeight.w700)),
        ],
      ),
    );
  }
}

/// Grupo de filas dentro de una tarjeta, separadas por una línea.
class _Group extends StatelessWidget {
  final List<Widget> children;

  const _Group({required this.children});

  @override
  Widget build(BuildContext context) {
    return GlassCard(
      radius: 20,
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          for (final (i, c) in children.indexed) ...[
            if (i > 0) Divider(height: 1, indent: 14, endIndent: 14, color: AppColors.cardBorder),
            c,
          ],
        ],
      ),
    );
  }
}

class _Tile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Color? iconColor;
  final VoidCallback onTap;

  const _Tile({required this.icon, required this.title, required this.onTap, this.subtitle, this.trailing, this.iconColor});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(color: AppColors.accentSoft, borderRadius: BorderRadius.circular(12)),
              child: Icon(icon, size: 20, color: iconColor ?? AppColors.accent),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: text.titleSmall),
                  if (subtitle != null) Text(subtitle!, style: text.bodySmall),
                ],
              ),
            ),
            trailing ?? Icon(LucideIcons.chevronRight, color: AppColors.textSubtle),
          ],
        ),
      ),
    );
  }
}

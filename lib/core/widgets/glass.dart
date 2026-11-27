import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../theme/app_colors.dart';

/// Fondo de la app. En oscuro: un halo verde en el centro que se apaga hasta
/// casi negro en los bordes (igual que el panel de administración). En claro:
/// un halo menta suave en el centro.
class AgroBackground extends StatelessWidget {
  final Widget child;

  const AgroBackground({super.key, required this.child});

  /// Centro del halo: un poco arriba de la mitad, donde está el contenido.
  static const _centro = Alignment(0, -0.15);

  @override
  Widget build(BuildContext context) {
    final p = AppColors.palette;
    return Stack(
      children: [
        // Se pinta una sola vez en su propia capa: cambiar de pestaña o hacer
        // scroll no vuelve a dibujar los degradados.
        Positioned.fill(
          child: RepaintBoundary(
            child: CustomPaint(
              painter: _HaloPainter(
                oscuro: p.isDark,
                fondo: p.background,
                escala: MediaQuery.devicePixelRatioOf(context),
              ),
            ),
          ),
        ),
        child,
      ],
    );
  }

  static List<Gradient> _capasOscuras(double alto) {
    final estirar = _Estirar(alto.clamp(1.0, 1.6));
    return [
      // Verde muy oscuro y amplio: da el tono general.
      RadialGradient(
        center: _centro,
        radius: 0.95,
        transform: estirar,
        colors: const [Color(0x8C042A23), Color(0x00042A23)],
      ),
      // Verde medio.
      const RadialGradient(
        center: _centro,
        radius: 0.75,
        colors: [Color(0x420B8F70), Color(0x000B8F70)],
      ),
      // Núcleo menta.
      const RadialGradient(
        center: _centro,
        radius: 0.45,
        colors: [Color(0x3820E3B2), Color(0x0020E3B2)],
      ),
      // Bordes casi negros.
      RadialGradient(
        radius: 0.72,
        transform: _Estirar(alto),
        stops: const [0.5, 1.0],
        colors: const [Color(0x00000000), Color(0xC7000000)],
      ),
    ];
  }

  static List<Gradient> _capasClaras(double alto) => [
        RadialGradient(
          center: _centro,
          radius: 0.8,
          transform: _Estirar(alto.clamp(1.0, 1.4)),
          colors: const [Color(0x666EE7B7), Color(0x006EE7B7)],
        ),
      ];
}

/// Pinta el fondo desde una imagen hecha una sola vez por tamaño y modo.
/// Los degradados de pantalla completa son caros de calcular en cada cuadro
/// (en un Huawei de gama media se llevaban casi 30 ms por cuadro al cambiar de
/// pestaña); una imagen ya hecha se dibuja casi gratis.
class _HaloPainter extends CustomPainter {
  final bool oscuro;
  final Color fondo;
  final double escala;
  const _HaloPainter({required this.oscuro, required this.fondo, required this.escala});

  static ui.Image? _imagen;
  static Object? _clave;

  static void _pintarCapas(Canvas canvas, Size size, bool oscuro, Color fondo) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = fondo);
    if (size.width <= 0) return;
    // Los degradados radiales se miden con el lado corto; se estiran a lo alto
    // para que el halo y el viñeteado sigan la forma de la pantalla.
    final alto = size.height / size.width;
    final capas = oscuro ? AgroBackground._capasOscuras(alto) : AgroBackground._capasClaras(alto);
    for (final g in capas) {
      canvas.drawRect(rect, Paint()..shader = g.createShader(rect));
    }
  }

  ui.Image _imagenPara(Size size) {
    final clave = (size, oscuro, fondo, escala);
    if (_imagen != null && _clave == clave) return _imagen!;
    // Media resolución basta: es un degradado suave y ocupa la cuarta parte de memoria.
    final f = escala / 2;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(f);
    _pintarCapas(canvas, size, oscuro, fondo);
    final imagen = recorder.endRecording().toImageSync(
      math.max(1, (size.width * f).ceil()),
      math.max(1, (size.height * f).ceil()),
    );
    _imagen?.dispose();
    _imagen = imagen;
    _clave = clave;
    return imagen;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final imagen = _imagenPara(size);
    paintImage(
      canvas: canvas,
      rect: Offset.zero & size,
      image: imagen,
      fit: BoxFit.fill,
      filterQuality: FilterQuality.medium,
    );
  }

  @override
  bool shouldRepaint(_HaloPainter old) => old.oscuro != oscuro || old.fondo != fondo || old.escala != escala;
}

/// Estira un degradado a lo alto desde el centro de la caja.
class _Estirar extends GradientTransform {
  final double factor;
  const _Estirar(this.factor);

  @override
  Matrix4 transform(Rect bounds, {TextDirection? textDirection}) {
    final c = bounds.center;
    return Matrix4.identity()
      ..translateByDouble(c.dx, c.dy, 0, 1)
      ..scaleByDouble(1, factor, 1, 1)
      ..translateByDouble(-c.dx, -c.dy, 0, 1);
  }
}

/// Tarjeta "glass": degradado suave, borde tenue y esquinas amplias.
class GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final bool highlight;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.radius = 20,
    this.highlight = false,
    this.onTap,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final shape = BorderRadius.circular(radius);
    final sombra = highlight ? AppColors.palette.highlightShadow : AppColors.palette.cardShadow;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: AppColors.cardGradient,
        borderRadius: shape,
        border: Border.all(
          color: highlight ? AppColors.cardBorderStrong : AppColors.cardBorder,
        ),
        // Una sombra difusa se recalcula en cada cuadro: solo se dibuja si se ve.
        boxShadow: sombra.a == 0
            ? null
            : [
                BoxShadow(
                  color: sombra,
                  blurRadius: highlight ? 18 : 14,
                  spreadRadius: highlight ? -8 : -6,
                  offset: Offset(0, highlight ? 8 : 5),
                ),
              ],
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          borderRadius: shape,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// Botón circular para acciones secundarias de cabecera.
class GlassCircleButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool showBadge;
  final double size;

  const GlassCircleButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.showBadge = false,
    this.size = 40,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          gradient: AppColors.buttonGradient,
          shape: BoxShape.circle,
          border: Border.all(color: AppColors.cardBorderStrong.withValues(alpha: 0.4)),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onPressed,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(icon, size: 18, color: AppColors.textMuted),
                if (showBadge)
                  Positioned(
                    top: size * 0.22,
                    right: size * 0.22,
                    child: Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: AppColors.warning,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Botón de acción. `primary` = degradado de acento con brillo; si no, satinado.
class AgroActionButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback onPressed;
  final bool primary;
  final double height;

  const AgroActionButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.primary = false,
    this.height = 52,
  });

  @override
  Widget build(BuildContext context) {
    final foreground = primary ? AppColors.onAccent : AppColors.text;
    final shape = BorderRadius.circular(16);

    return Container(
      height: height,
      decoration: BoxDecoration(
        gradient: primary ? AppColors.ctaGradient : AppColors.buttonGradient,
        borderRadius: shape,
        border: primary ? null : Border.all(color: AppColors.cardBorderStrong.withValues(alpha: 0.6)),
        boxShadow: primary
            ? [
                BoxShadow(
                  color: AppColors.palette.ctaGlow,
                  blurRadius: 16,
                  spreadRadius: -4,
                ),
              ]
            : null,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: shape,
          onTap: onPressed,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: primary ? AppColors.onAccent : AppColors.accent),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: foreground,
                        fontWeight: primary ? FontWeight.w800 : FontWeight.w600,
                      ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Encabezado de sección en mayúsculas con acción opcional a la derecha.
class SectionHeader extends StatelessWidget {
  final String title;
  final String? actionLabel;
  final VoidCallback? onAction;

  const SectionHeader({super.key, required this.title, this.actionLabel, this.onAction});

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title.toUpperCase(),
              style: text.labelSmall?.copyWith(
                color: AppColors.textMuted,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.2,
              ),
            ),
          ),
          if (actionLabel != null)
            GestureDetector(
              onTap: onAction,
              child: Text(
                actionLabel!,
                style: text.labelMedium?.copyWith(
                  color: AppColors.accent,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Cuadrícula cuyas filas toman el alto de su contenido (no un alto
/// proporcional al ancho): no se desborda en pantallas angostas ni con la
/// letra agrandada. Las tarjetas de una misma fila quedan del mismo alto.
class GrillaAjustada extends StatelessWidget {
  final int columnas;
  final double espacio;
  final List<Widget> children;

  const GrillaAjustada({super.key, required this.columnas, this.espacio = 10, required this.children});

  @override
  Widget build(BuildContext context) {
    final filas = [for (var i = 0; i < children.length; i += columnas) children.sublist(i, (i + columnas).clamp(0, children.length))];
    return Column(
      children: [
        for (final (f, fila) in filas.indexed)
          Padding(
            padding: EdgeInsets.only(bottom: f < filas.length - 1 ? espacio : 0),
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var c = 0; c < columnas; c++) ...[
                    if (c > 0) SizedBox(width: espacio),
                    Expanded(child: c < fila.length ? fila[c] : const SizedBox.shrink()),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

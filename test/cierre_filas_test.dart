import 'package:agrocontrol/core/providers/app_providers.dart';
import 'package:agrocontrol/core/theme/app_theme.dart';
import 'package:agrocontrol/features/planillas/data/datasources/planilla_local_datasource.dart';
import 'package:agrocontrol/features/planillas/domain/entities/cierre_filas.dart';
import 'package:agrocontrol/features/planillas/domain/entities/planilla.dart';
import 'package:agrocontrol/features/planillas/domain/entities/plantilla_cultivo.dart';
import 'package:agrocontrol/features/planillas/presentation/screens/hoja_anotacion_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

/// Guarda en memoria lo que la hoja manda a la base.
class _Memoria extends PlanillaLocalDatasource {
  Map<String, dynamic>? ultima;

  @override
  Future<List<Map<String, dynamic>>> listPlanillas(int campanaId) async => const [];

  @override
  Future<void> updatePlanilla(int id, Map<String, dynamic> data) async => ultima = data;

  List<dynamic> get filas => Planilla.fromMap({...ultima!, 'id': 1}).payload['filas'] as List;
}

Planilla _hoja(List<Map<String, dynamic>> filas) => Planilla(
      id: 1,
      uuidLocal: 'u',
      campanaId: 1,
      cultivo: 'Tomate',
      tipo: 'matricial',
      fecha: '2026-12-02',
      payload: {
        'calidades': [
          {'codigo': 'I', 'nombre': 'Primera'},
          {'codigo': 'II', 'nombre': 'Segunda'},
        ],
        'filas': filas,
      },
      createdAt: '2026-12-02',
      updatedAt: '2026-12-02',
    );

Map<String, dynamic> _fila(int a, int b, {bool? cerrada}) => {
      'calidades': {'I': a, 'II': b},
      if (cerrada != null) 'cerrada': cerrada,
    };

void main() {
  setUpAll(() => initializeDateFormatting('es'));

  group('CierreFilas', () {
    test('avanzar a una fila de abajo cierra la anterior si tiene datos', () {
      final c = CierreFilas.vacias(3);
      expect(c.alSalir(0, 1, conDatos: true), 0);
      expect(c.editable(0), isFalse);
      expect(c.alSalir(1, 2, conDatos: false), isNull);
      expect(c.editable(1), isTrue);
    });

    test('volver hacia arriba o cerrar el teclado no cierra una fila a medias', () {
      final c = CierreFilas.vacias(3);
      expect(c.alSalir(1, 0, conDatos: true), isNull);
      expect(c.alSalir(1, null, conDatos: true), isNull);
      expect(c.editable(1), isTrue);
    });

    test('una fila en corrección se vuelve a cerrar al salir de ella', () {
      final c = CierreFilas([true, false]);
      c.corregir(0);
      expect(c.editable(0), isTrue);
      expect(c.alSalir(0, null, conDatos: true), 0);
      expect(c.editable(0), isFalse);
    });

    test('las hojas de versiones anteriores entran con sus filas anotadas cerradas', () {
      final c = CierreFilas.desdePayload([
        {'fila': 1},
        {'fila': 2},
        {'fila': 3, 'cerrada': false},
      ], [95, 0, 10]);
      expect([c.cerrada(0), c.cerrada(1), c.cerrada(2)], [true, false, false]);
    });

    test('la próxima abierta salta las cerradas', () {
      expect(CierreFilas([false, true, false]).siguienteAbierta(0), 2);
      expect(CierreFilas([false, true]).siguienteAbierta(0), isNull);
    });
  });

  group('Hoja de anotación', () {
    late _Memoria memoria;

    Future<void> abrir(WidgetTester tester, Planilla hoja) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 2.5;
      addTearDown(tester.view.reset);
      memoria = _Memoria();
      await tester.pumpWidget(ProviderScope(
        overrides: [planillaLocalDatasourceProvider.overrideWithValue(memoria)],
        child: MaterialApp(
          theme: AppTheme.dark,
          home: HojaAnotacionScreen(
            campanaId: 1,
            cultivo: 'Tomate',
            numeroHoja: 1,
            plantilla: PlantillaCultivo.basica('Tomate'),
            planilla: hoja,
          ),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 500));
    }

    Finder fila(int f, String estado) => find.byKey(ValueKey('fila-$f-$estado'));

    /// Celda de la fila [f]: se toca a la derecha de su número.
    Future<void> tocar(WidgetTester tester, int f, String estado, double dx) async {
      final base = find.byKey(ValueKey('fila-$f-$estado'));
      await tester.ensureVisible(base);
      await tester.pump();
      await tester.tapAt(tester.getCenter(base) + Offset(dx, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    Future<void> tecla(WidgetTester tester, String t) async {
      await tester.tap(find.text(t).last);
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('llenar la fila y pasar a la siguiente la cierra, la guarda y la protege', (tester) async {
      await abrir(tester, _hoja([_fila(0, 0, cerrada: false), _fila(0, 0, cerrada: false)]));

      await tocar(tester, 0, 'abierta', 50);
      await tecla(tester, '7');
      await tecla(tester, 'Siguiente');
      await tecla(tester, '5');
      await tecla(tester, 'Cerrar fila');
      await tester.pump(const Duration(milliseconds: 300));

      expect(fila(0, 'cerrada'), findsOneWidget);
      expect(fila(1, 'abierta'), findsOneWidget);
      expect(find.textContaining('Fila 1 cerrada · 12'), findsOneWidget);
      expect(memoria.filas[0]['cerrada'], isTrue);
      expect(memoria.filas[0]['calidades'], {'I': 7, 'II': 5});

      // Tocar la fila cerrada no la edita: pregunta.
      await tocar(tester, 0, 'cerrada', 50);
      expect(find.text('La fila 1 ya está cerrada'), findsOneWidget);
      await tester.tap(find.text('No tocar, seguir anotando'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      // Lo que se escribe sigue yendo a la fila 2.
      await tecla(tester, '9');
      await tester.pump(const Duration(seconds: 1));
      expect(memoria.filas[0]['calidades'], {'I': 7, 'II': 5});
      expect(memoria.filas[1]['calidades'], {'I': 9, 'II': 0});
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('corregir abre la fila y al terminar se cierra de nuevo', (tester) async {
      await abrir(tester, _hoja([_fila(22, 68), _fila(0, 0)]));

      await tocar(tester, 0, 'cerrada', 50);
      await tester.tap(find.text('Corregir la fila 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fila(0, 'corrigiendo'), findsOneWidget);
      expect(find.textContaining('Corrigiendo fila 1'), findsOneWidget);

      await tecla(tester, '+1');
      await tecla(tester, 'Listo');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(fila(0, 'cerrada'), findsOneWidget);
      expect(memoria.filas[0]['calidades'], {'I': 23, 'II': 68});
      expect(memoria.filas[0]['cerrada'], isTrue);
      await tester.pump(const Duration(seconds: 3));
    });
  });
}

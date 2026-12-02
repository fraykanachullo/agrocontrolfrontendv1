/// Qué filas de la hoja ya se terminaron y no se tocan por accidente.
///
/// En el campo se anota rápido: si se pierde la concentración es fácil escribir
/// encima de una fila terminada y la hoja se descuadra. Una fila cerrada solo
/// cambia si el anotador pide corregirla.
class CierreFilas {
  final List<bool> _cerradas;

  /// Fila cerrada que se abrió a propósito (null si ninguna).
  int? corrigiendo;

  CierreFilas(Iterable<bool> cerradas) : _cerradas = List.of(cerradas);

  /// Lee las filas guardadas. Las hojas de versiones anteriores no traen la
  /// marca: sus filas con anotaciones entran cerradas.
  factory CierreFilas.desdePayload(List<dynamic> filas, List<int> totales) => CierreFilas([
        for (var f = 0; f < filas.length; f++) ((filas[f] as Map)['cerrada'] as bool?) ?? totales[f] > 0,
      ]);

  factory CierreFilas.vacias(int filas) => CierreFilas(List.filled(filas, false));

  bool cerrada(int f) => _cerradas[f];

  /// Se puede escribir en la fila: está abierta o se pidió corregirla.
  bool editable(int f) => !_cerradas[f] || corrigiendo == f;

  void cerrar(int f) {
    _cerradas[f] = true;
    if (corrigiendo == f) corrigiendo = null;
  }

  void corregir(int f) => corrigiendo = f;

  /// La selección sale de [desde] hacia [hacia] (null: se cerró el teclado).
  /// Devuelve la fila que quedó cerrada, o null.
  ///
  /// Se cierra al avanzar a una fila de más abajo, si tiene algo anotado. Una
  /// fila en corrección se vuelve a cerrar siempre que se sale de ella.
  int? alSalir(int desde, int? hacia, {required bool conDatos}) {
    if (hacia == desde) return null;
    final corregida = corrigiendo == desde;
    final avanza = hacia != null && hacia > desde && conDatos && !_cerradas[desde];
    if (!corregida && !avanza) return null;
    cerrar(desde);
    return desde;
  }

  /// Primera fila abierta después de [f], o null.
  int? siguienteAbierta(int f) {
    for (var i = f + 1; i < _cerradas.length; i++) {
      if (!_cerradas[i]) return i;
    }
    return null;
  }

  void agregar() => _cerradas.add(false);

  void quitar(int f) {
    _cerradas.removeAt(f);
    corrigiendo = null;
  }

  List<bool> copia() => List.of(_cerradas);

  void restaurar(List<bool> cerradas) {
    _cerradas
      ..clear()
      ..addAll(cerradas);
    corrigiendo = null;
  }
}

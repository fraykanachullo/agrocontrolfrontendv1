import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agrocontrol/core/backup/respaldo_nube.dart';
import 'package:agrocontrol/core/network/dio_client.dart';
import 'package:agrocontrol/features/auth/data/datasources/auth_local_datasource.dart';
import 'package:agrocontrol/features/auth/data/datasources/auth_remote_datasource.dart';
import 'package:agrocontrol/features/auth/data/models/auth_response_model.dart';
import 'package:agrocontrol/features/auth/data/models/user_model.dart';
import 'package:agrocontrol/features/auth/data/repositories/auth_repository_impl.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

DioException _rechazo(int codigo) {
  final o = RequestOptions(path: '/');
  return DioException(requestOptions: o, response: Response(requestOptions: o, statusCode: codigo));
}

DioException get _sinSenal => DioException(requestOptions: RequestOptions(path: '/'), type: DioExceptionType.connectionError);

UserModel _usuario(String email) => UserModel(id: '7', nombreCompleto: 'Rosa', email: email, planSuscripcion: 'gratuito', tenantId: 7);

class _Remoto implements AuthRemoteDatasource {
  Object? falloLogin, falloRegistro;
  int registros = 0;

  AuthResponseModel _ok(String email) =>
      AuthResponseModel(success: true, user: _usuario(email), token: 'tok', tokenType: 'Bearer', message: '');

  @override
  Future<AuthResponseModel> login(String email, String password) async => falloLogin != null ? throw falloLogin! : _ok(email);

  @override
  Future<AuthResponseModel> register({
    required String nombre,
    required String email,
    required String password,
    required String passwordConfirmation,
  }) async {
    registros++;
    return falloRegistro != null ? throw falloRegistro! : _ok(email);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Local implements AuthLocalDatasource {
  String? token;
  String? dueno;
  UserModel? offline;

  @override
  Future<void> asegurarDueno(String email) async {}
  @override
  Future<void> guardarDueno(String email) async => dueno = email;
  @override
  Future<void> saveToken(String t) async => token = t;
  @override
  Future<void> saveUser(UserModel u) async {}
  @override
  Future<void> saveUserToDb(UserModel u, {String? password}) async {}
  @override
  Future<UserModel?> loginOffline(String email, String password) async => offline;

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Servidor implements HttpClientAdapter {
  RequestOptions? pedido;
  Uint8List cuerpo = Uint8List(0);

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body, Future<void>? cancel) async {
    pedido = options;
    final b = BytesBuilder();
    await for (final parte in body ?? const Stream<Uint8List>.empty()) {
      b.add(parte);
    }
    cuerpo = b.toBytes();
    return ResponseBody.fromString('{"success":true}', 201, headers: {Headers.contentTypeHeader: [Headers.jsonContentType]});
  }

  @override
  void close({bool force = false}) {}
}

class _Cliente extends DioClient {
  final Dio _d;
  _Cliente(HttpClientAdapter a)
      : _d = Dio(BaseOptions(baseUrl: 'http://s', headers: {'Content-Type': 'application/json'}))..httpClientAdapter = a;
  @override
  Dio get dio => _d;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Remoto remoto;
  late _Local local;
  late AuthRepositoryImpl repo;

  setUp(() {
    remoto = _Remoto();
    local = _Local();
    repo = AuthRepositoryImpl(remoto, local);
  });

  test('si el servidor rechaza el registro no se crea una cuenta solo local', () async {
    remoto.falloRegistro = _rechazo(422);
    await expectLater(repo.register(nombre: 'Rosa', email: 'r@x.pe', password: '12345678'), throwsA(isA<DioException>()));
    expect(local.dueno, isNull);
  });

  test('sin señal el registro crea la cuenta en el teléfono', () async {
    remoto.falloRegistro = _sinSenal;
    final u = await repo.register(nombre: 'Rosa', email: 'r@x.pe', password: '12345678');
    expect(u.email, 'r@x.pe');
    expect(local.token, isNull);
  });

  test('una cuenta creada sin señal se registra en el servidor al entrar con internet', () async {
    remoto.falloLogin = _rechazo(422);
    local.offline = _usuario('r@x.pe');
    await repo.login('r@x.pe', '12345678');
    expect(remoto.registros, 1);
    expect(local.token, 'tok');
  });

  test('sin señal entra con la cuenta del teléfono y no intenta registrarla', () async {
    remoto.falloLogin = _sinSenal;
    local.offline = _usuario('r@x.pe');
    await repo.login('r@x.pe', '12345678');
    expect(remoto.registros, 0);
  });

  test('el respaldo se sube una vez al día', () {
    final ahora = DateTime(2026, 12, 2, 10);
    expect(tocaRespaldar(null, ahora), isTrue);
    expect(tocaRespaldar(ahora.subtract(const Duration(hours: 23)), ahora), isFalse);
    expect(tocaRespaldar(ahora.subtract(const Duration(hours: 24)), ahora), isTrue);
  });

  test('sube el zip completo como formulario con su huella y borra el temporal', () async {
    final dir = Directory.systemTemp.createTempSync('nube');
    addTearDown(() => dir.deleteSync(recursive: true));
    final zip = File('${dir.path}/r.zip')..writeAsBytesSync(utf8.encode('PKdatos'));
    final huella = sha256.convert(utf8.encode('PKdatos')).toString();
    final servidor = _Servidor();

    expect(await RespaldoNube(_Cliente(servidor), exportar: () async => zip).subir(), isTrue);

    expect(servidor.pedido!.headers['content-type'] ?? servidor.pedido!.contentType, contains('multipart/form-data'));
    final texto = utf8.decode(servidor.cuerpo, allowMalformed: true);
    expect(texto, contains('PKdatos'));
    expect(texto, contains(huella));
    expect(zip.existsSync(), isFalse);
  });

  test('con datos móviles no sube solo un respaldo pesado', () async {
    final dir = Directory.systemTemp.createTempSync('nube');
    addTearDown(() => dir.deleteSync(recursive: true));
    final zip = File('${dir.path}/r.zip')..writeAsBytesSync(Uint8List(bytesMaximosConDatos + 1));
    final servidor = _Servidor();

    expect(await RespaldoNube(_Cliente(servidor), exportar: () async => zip).subir(soloSiEsLiviano: true), isFalse);
    expect(servidor.pedido, isNull);
  });
}

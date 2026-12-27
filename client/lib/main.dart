import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

const appVersion = '0.4.2';
const githubRepo = 'zkx0529/KevinChat';

// Single instance: hold a loopback port as a mutex; a second launch
// finds it taken and exits instead of opening another window.
ServerSocket? _instanceLock;

// Image.network uses the global HttpClient, which rejects the server's
// self-signed certificate. Accept it only for loopback / tunnel hosts.
class _ServerCertOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.badCertificateCallback = (cert, host, port) =>
        host == '127.0.0.1' ||
        host == 'localhost' ||
        host.startsWith('frp-') && host.endsWith('.com');
    return client;
  }
}

Future<void> main() async {
  HttpOverrides.global = _ServerCertOverrides();
  try {
    _instanceLock =
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 18788);
  } catch (_) {
    exit(0);
  }
  runApp(const KevinChatApp());
}

class KevinChatApp extends StatelessWidget {
  const KevinChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'KevinChat',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1DB954)),
        useMaterial3: true,
      ),
      home: const RootPage(),
    );
  }
}

// ---------- settings ----------
class Settings {
  Settings({
    this.server = 'https://127.0.0.1:18787',
    this.username = '',
    this.token = '',
    this.provider = 'kevin',
    this.model = 'deepseek-flash',
    this.effort = 'high',
    this.contextTokens = 16000,
    this.webSearch = false,
  });
  String server;
  String username;
  String token;
  String provider; // kevin | deepseek
  String model;
  String effort; // low | medium | high
  int contextTokens;
  bool webSearch;

  static File get _file {
    final appData = Platform.environment['APPDATA'] ?? Directory.systemTemp.path;
    final dir = Directory('$appData${Platform.pathSeparator}KevinChat');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}settings.json');
  }

  static Settings load() {
    try {
      final j = jsonDecode(_file.readAsStringSync()) as Map<String, dynamic>;
      return Settings(
        server: _migrateServer(j['server'] as String? ?? 'https://127.0.0.1:18787'),
        username: j['username'] as String? ?? '',
        token: j['token'] as String? ?? '',
        provider: j['provider'] as String? ?? 'kevin',
        model: j['model'] as String? ?? 'deepseek-flash',
        effort: j['effort'] as String? ?? 'high',
        contextTokens: j['contextTokens'] as int? ?? 16000,
        webSearch: j['webSearch'] as bool? ?? false,
      );
    } catch (_) {
      return Settings();
    }
  }

  void save() {
    try {
      _file.writeAsStringSync(jsonEncode({
        'server': server, 'username': username, 'token': token,
        'provider': provider, 'model': model, 'effort': effort,
        'contextTokens': contextTokens, 'webSearch': webSearch,
      }));
    } catch (_) {}
  }
}

// The local service serves HTTPS (self-signed); old saved http loopback
// addresses would fail to connect, migrate them.
String _migrateServer(String s) {
  if (s.startsWith('http://127.0.0.1') || s.startsWith('http://localhost')) {
    return s.replaceFirst('http://', 'https://');
  }
  return s;
}

String normalizeServer(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return s;
  if (!s.startsWith('http://') && !s.startsWith('https://')) s = 'http://$s';
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

bool isLoopbackServer(String server) {
  final host = Uri.tryParse(server)?.host ?? '';
  return host == '127.0.0.1' || host == 'localhost' || host == '::1';
}

// ---------- http ----------
class Api {
  Api(this.base, this.token);
  final String base;
  String token;

  Future<dynamic> request(String method, String path, [Map<String, dynamic>? body]) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    // Tunnel nodes may present self-signed certs (auto-HTTPS); accept them
    // so the user is not blocked, auth still protects the account.
    client.badCertificateCallback = (cert, host, port) => true;
    try {
      final req = await client.openUrl(method, Uri.parse('$base$path'));
      if (token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final resp = await req.close();
      final text = await resp.transform(utf8.decoder).join();
      final data = text.isEmpty ? null : jsonDecode(text);
      if (resp.statusCode >= 400) {
        final msg = (data is Map && data['error'] != null) ? data['error'] as String : 'HTTP ${resp.statusCode}';
        throw ApiException(resp.statusCode, msg);
      }
      return data;
    } finally {
      client.close(force: true);
    }
  }
}

extension ApiFiles on Api {
  Future<dynamic> upload(String path, String filename, String mime, List<int> bytes) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    client.badCertificateCallback = (cert, host, port) => true;
    try {
      final req = await client.postUrl(Uri.parse('$base$path'));
      req.headers.set('Authorization', 'Bearer $token');
      req.headers.set('X-Filename', Uri.encodeComponent(filename));
      req.headers.contentType = ContentType.parse(mime);
      req.add(bytes);
      final resp = await req.close();
      final text = await resp.transform(utf8.decoder).join();
      if (resp.statusCode >= 400) throw ApiException(resp.statusCode, text);
      return jsonDecode(text);
    } finally {
      client.close(force: true);
    }
  }

  Future<List<int>> download(String path) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    client.badCertificateCallback = (cert, host, port) => true;
    try {
      final req = await client.getUrl(Uri.parse('$base$path'));
      req.headers.set('Authorization', 'Bearer $token');
      final resp = await req.close();
      if (resp.statusCode >= 400) throw ApiException(resp.statusCode, 'download failed');
      final chunks = <int>[];
      await for (final c in resp) {
        chunks.addAll(c);
      }
      return chunks;
    } finally {
      client.close(force: true);
    }
  }
}

String mimeFor(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  const map = {
    'png': 'image/png', 'jpg': 'image/jpeg', 'jpeg': 'image/jpeg',
    'gif': 'image/gif', 'webp': 'image/webp', 'bmp': 'image/bmp',
    'pdf': 'application/pdf', 'txt': 'text/plain', 'md': 'text/plain',
    'zip': 'application/zip', 'mp3': 'audio/mpeg', 'mp4': 'video/mp4',
    'doc': 'application/msword',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls': 'application/vnd.ms-excel',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  };
  return map[ext] ?? 'application/octet-stream';
}

String sizeLabel(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
}

class ApiException implements Exception {
  ApiException(this.code, this.message);
  final int code;
  final String message;
  @override
  String toString() => message;
}

Future<void> ensureLocalService(String server) async {
  if (!isLoopbackServer(server)) return;
  try {
    await Api(server, '').request('GET', '/health');
    return;
  } catch (_) {}
  try {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    // Installed layout: server next to exe. Dev layout: ../server.
    var serverDir = Directory('$exeDir${Platform.pathSeparator}server');
    if (!File('${serverDir.path}${Platform.pathSeparator}server.js').existsSync()) {
      serverDir = Directory('$exeDir${Platform.pathSeparator}..${Platform.pathSeparator}server');
    }
    final script = File('${serverDir.path}${Platform.pathSeparator}server.js');
    if (await script.exists()) {
      // Portable layout bundles node.exe next to server.js; else use PATH.
      final bundledNode =
          File('${serverDir.path}${Platform.pathSeparator}node.exe');
      await Process.start(
          bundledNode.existsSync() ? bundledNode.path : 'node', [script.path],
          workingDirectory: serverDir.path, mode: ProcessStartMode.detached);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  } catch (_) {}
}

// ---------- root ----------
class RootPage extends StatefulWidget {
  const RootPage({super.key});
  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> {
  final Settings _settings = Settings.load();
  bool _checking = true;
  bool _loggedIn = false;

  @override
  void initState() {
    super.initState();
    _tryAutoLogin();
    _checkUpdate();
  }

  // On launch, check GitHub Releases for a newer version. Silent when
  // up to date or unreachable; popup with one-click download+install
  // when a newer release exists.
  Future<void> _checkUpdate() async {
    try {
      // Use github.com redirect instead of api.github.com: the API's
      // unauthenticated rate limit is shared per exit IP and easily hit.
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      await _applySystemProxy(client);
      final req = await client.getUrl(
          Uri.parse('https://github.com/$githubRepo/releases/latest'));
      req.followRedirects = false;
      req.headers.set('User-Agent', 'KevinChat/$appVersion');
      final res = await req.close();
      await res.drain<void>();
      final location = res.headers.value('location') ?? '';
      final m = RegExp(r'/releases/tag/v([0-9.]+)').firstMatch(location);
      if (m == null) return;
      final tag = m.group(1)!;
      if (!_isNewer(tag, appVersion) || !mounted) return;
      final url =
          'https://github.com/$githubRepo/releases/download/v$tag/KevinChat-Setup-$tag.exe';
      final go = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('发现新版本 v$tag'),
          content: Text('当前版本 v$appVersion，是否下载更新到 v$tag？'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('以后再说')),
            FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('下载更新')),
          ],
        ),
      );
      if (go == true) await _downloadAndInstall(url, tag);
    } catch (_) {}
  }

  // Respect the Windows system proxy (e.g. Clash) for GitHub access.
  Future<void> _applySystemProxy(HttpClient client) async {
    try {
      final r = await Process.run('reg', [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
        '/v', 'ProxyServer',
      ]);
      final m = RegExp(r'REG_SZ\s+(\S+)').firstMatch('${r.stdout}');
      final e = await Process.run('reg', [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
        '/v', 'ProxyEnable',
      ]);
      if (m != null && '${e.stdout}'.contains('0x1')) {
        final server = m.group(1)!;
        client.findProxy = (uri) => 'PROXY $server';
      }
    } catch (_) {}
  }

  bool _isNewer(String a, String b) {
    final pa = a.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final pb = b.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    for (var i = 0; i < 3; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }

  Future<void> _downloadAndInstall(String url, String tag) async {
    var progress = 0.0;
    void Function(void Function())? setDlg;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) {
          setDlg = setState;
          return AlertDialog(
            title: Text('正在下载 v$tag'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              LinearProgressIndicator(
                  value: progress > 0 ? progress : null),
              const SizedBox(height: 12),
              Text('${(progress * 100).toStringAsFixed(0)}%'),
            ]),
          );
        },
      ),
    );
    try {
      final client = HttpClient();
      await _applySystemProxy(client);
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set('User-Agent', 'KevinChat/$appVersion');
      final res = await req.close();
      final total = res.contentLength;
      final file = File(
          '${Directory.systemTemp.path}${Platform.pathSeparator}KevinChat-Setup-$tag.exe');
      final sink = file.openWrite();
      var received = 0;
      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) {
          progress = received / total;
          setDlg?.call(() {});
        }
      }
      await sink.close();
      // Silent install over the current version, then quit so files
      // are not locked.
      await Process.start(file.path, ['/SILENT', '/SUPPRESSMSGBOXES'],
          mode: ProcessStartMode.detached);
      await Future.delayed(const Duration(seconds: 1));
      exit(0);
    } catch (_) {
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('更新下载失败，检查网络后重试')));
      }
    }
  }

  Future<void> _tryAutoLogin() async {
    if (_settings.token.isNotEmpty) {
      await ensureLocalService(_settings.server);
      try {
        await Api(_settings.server, _settings.token).request('GET', '/api/messages?after=999999999');
        if (mounted) {
          setState(() {
            _loggedIn = true;
            _checking = false;
          });
          return;
        }
      } catch (_) {
        _settings.token = '';
        _settings.save();
      }
    }
    if (mounted) setState(() => _checking = false);
  }

  @override
  Widget build(BuildContext context) {
    if (_checking) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (_loggedIn) {
      return ChatPage(
        settings: _settings,
        onLogout: () => setState(() => _loggedIn = false),
      );
    }
    return LoginPage(
      settings: _settings,
      onLoggedIn: () => setState(() => _loggedIn = true),
    );
  }
}

// ---------- login ----------
class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.settings, required this.onLoggedIn});
  final Settings settings;
  final VoidCallback onLoggedIn;
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  late final TextEditingController _server = TextEditingController(text: widget.settings.server);
  late final TextEditingController _username = TextEditingController(text: widget.settings.username);
  final TextEditingController _password = TextEditingController();
  bool _showPassword = false;
  bool _busy = false;
  bool? _setupRequired;
  String? _error;

  Future<void> _checkSetup(String server) async {
    try {
      final data = await Api(server, '').request('GET', '/api/status') as Map<String, dynamic>;
      if (mounted) setState(() => _setupRequired = data['setupRequired'] as bool? ?? false);
    } catch (_) {
      if (mounted) setState(() => _setupRequired = null);
    }
  }

  Future<void> _submit() async {
    final server = normalizeServer(_server.text);
    final username = _username.text.trim();
    final password = _password.text;
    if (server.isEmpty || username.isEmpty || password.isEmpty) {
      setState(() => _error = '服务器地址、账号、密码都要填');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ensureLocalService(server);
      await _checkSetup(server);
      final api = Api(server, '');
      if (_setupRequired == true) {
        if (!isLoopbackServer(server)) {
          throw ApiException(403, '首次创建账号只能在本机地址（127.0.0.1）下进行');
        }
        await api.request('POST', '/api/setup', {'username': username, 'password': password});
      }
      final data = await api.request('POST', '/api/login', {'username': username, 'password': password})
          as Map<String, dynamic>;
      widget.settings
        ..server = server
        ..username = username
        ..token = data['token'] as String
        ..save();
      widget.onLoggedIn();
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = '连不上服务器，检查地址和穿透隧道是否启动');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('KevinChat', style: TextStyle(fontSize: 28, fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                Text(
                  _setupRequired == true ? '首次使用：创建你的账号' : '登录后和 Kevin 对话',
                  style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 24),
                TextField(
                  controller: _server,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: '如 https://frp-xxx.com:12345 或 127.0.0.1:18787',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _username,
                  decoration: const InputDecoration(labelText: '账号', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _password,
                  obscureText: !_showPassword,
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    labelText: '密码',
                    helperText: _setupRequired == true ? '至少 8 位' : null,
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      icon: Icon(_showPassword
                          ? Icons.visibility_off
                          : Icons.visibility),
                      onPressed: () =>
                          setState(() => _showPassword = !_showPassword),
                    ),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 14),
                  Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
                const SizedBox(height: 22),
                FilledButton(
                  onPressed: _busy ? null : _submit,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(_busy ? '连接中…' : (_setupRequired == true ? '创建账号并登录' : '登录')),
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

// ---------- chat ----------
class ChatMessage {
  ChatMessage({
    required this.id,
    required this.role,
    required this.text,
    required this.ts,
    this.kind = 'text',
    this.fileId,
    this.fileName,
    this.fileSize,
    this.provider,
    this.answered,
  });
  final int id;
  final String role;
  final String text;
  final DateTime ts;
  final String kind; // text | image | file
  final String? fileId;
  final String? fileName;
  final int? fileSize;
  final String? provider;
  final bool? answered;
  bool get isUser => role == 'user';
  factory ChatMessage.fromJson(Map<String, dynamic> j) {
    final f = j['file'] as Map<String, dynamic>?;
    return ChatMessage(
      id: j['id'] as int,
      role: j['role'] as String,
      text: j['text'] as String? ?? '',
      ts: DateTime.parse(j['ts'] as String).toLocal(),
      kind: j['kind'] as String? ?? 'text',
      fileId: f?['id'] as String?,
      fileName: f?['name'] as String?,
      fileSize: f?['size'] as int?,
      provider: j['provider'] as String?,
      answered: j['answered'] as bool?,
    );
  }
}

class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.settings, required this.onLogout});
  final Settings settings;
  final VoidCallback onLogout;
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final List<ChatMessage> _messages = [];
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final FocusNode _inputFocus = FocusNode();
  Timer? _timer;
  bool _online = false;
  bool _sending = false;
  DateTime? _lastBridgeSeen;
  int _lastId = 0;

  Api get _api => Api(widget.settings.server, widget.settings.token);

  @override
  void initState() {
    super.initState();
    _poll();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _input.dispose();
    _scroll.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  Future<void> _poll() async {
    try {
      final data = await _api.request('GET', '/api/messages?after=$_lastId') as Map<String, dynamic>;
      final list = (data['messages'] as List).cast<Map<String, dynamic>>();
      final seen = data['lastBridgeSeen'] as String?;
      if (!mounted) return;
      setState(() {
        _online = true;
        _lastBridgeSeen = seen == null ? null : DateTime.parse(seen).toLocal();
        for (final j in list) {
          final m = ChatMessage.fromJson(j);
          if (m.id > _lastId) {
            _messages.add(m);
            _lastId = m.id;
          }
        }
      });
      if (list.isNotEmpty) _scrollToBottom();
    } on ApiException catch (e) {
      if (e.code == 401) _logout();
    } catch (_) {
      if (mounted && _online) setState(() => _online = false);
    }
  }

  void _logout() {
    widget.settings.token = '';
    widget.settings.save();
    widget.onLogout();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(_scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
      }
    });
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await _api.request('POST', '/api/messages', {
        'text': text,
        'provider': widget.settings.provider,
        'model': widget.settings.model,
        'effort': widget.settings.effort,
        'contextTokens': widget.settings.contextTokens,
        'webSearch': widget.settings.webSearch,
      });
      _input.clear();
      await _poll();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('发送失败：连不上服务器，检查穿透隧道')),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
      _inputFocus.requestFocus();
    }
  }


  // Ctrl+V: if the clipboard holds a screenshot/image, send it directly;
  // otherwise fall back to normal text paste.
  Future<void> _handlePaste() async {
    try {
      final tmp = File(
          '${Directory.systemTemp.path}\\kevinchat-paste-${DateTime.now().millisecondsSinceEpoch}.png');
      final script =
          "Add-Type -AssemblyName System.Windows.Forms; Add-Type -AssemblyName System.Drawing; "
          "\$img = [System.Windows.Forms.Clipboard]::GetImage(); "
          "if (\$img) { \$img.Save('${tmp.path}', [System.Drawing.Imaging.ImageFormat]::Png); 'IMG' } else { 'NONE' }";
      final result = await Process.run(
          'powershell', ['-NoProfile', '-Command', script],
          runInShell: false);
      if ('${result.stdout}'.contains('IMG') && await tmp.exists()) {
        final bytes = await tmp.readAsBytes();
        await tmp.delete().catchError((_) => tmp);
        setState(() => _sending = true);
        try {
          await _api.upload('/api/upload', '截图.png', 'image/png', bytes);
          await _poll();
        } finally {
          if (mounted) setState(() => _sending = false);
        }
        return;
      }
    } catch (_) {}
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) {
      final sel = _input.selection;
      final cur = _input.text;
      final start = sel.start < 0 ? cur.length : sel.start;
      final end = sel.end < 0 ? cur.length : sel.end;
      _input.value = TextEditingValue(
        text: cur.replaceRange(start, end, text),
        selection: TextSelection.collapsed(offset: start + text.length),
      );
    }
  }

  Future<void> _pickAndSend() async {
    final files = await FilePicker.pickFiles();
    if (files.isEmpty) return;
    final picked = files.single;
    final path = picked.path;
    if (path == null) return;
    final bytes = await File(path).readAsBytes();
    if (bytes.length > 50 * 1024 * 1024) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('文件超过 50MB，发不了')),
        );
      }
      return;
    }
    setState(() => _sending = true);
    try {
      await _api.upload('/api/upload', picked.name, mimeFor(picked.name), bytes);
      await _poll();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('发送失败：连不上服务器，检查穿透隧道')),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }


  String? _downloadsPath;

  // The real Downloads folder can be moved (e.g. to E:\\Downloads);
  // read it from the registry instead of assuming %USERPROFILE%\\Downloads.
  Future<Directory> _downloadsDir() async {
    if (_downloadsPath == null) {
      try {
        final r = await Process.run('reg', [
          'query',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders',
          '/v',
          '{374DE290-123F-4565-9164-39C4925E467B}',
        ]);
        final m = RegExp(r'REG_EXPAND_SZ\s+(.+)').firstMatch('${r.stdout}');
        if (m != null) {
          var path = m.group(1)!.trim();
          path = path.replaceAllMapped(RegExp(r'%([^%]+)%'), (mm) =>
              Platform.environment[mm.group(1)] ?? mm.group(0)!);
          _downloadsPath = path;
        }
      } catch (_) {}
      _downloadsPath ??=
          '${Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path}${Platform.pathSeparator}Downloads';
    }
    final dir = Directory(_downloadsPath!);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return dir;
  }

  Future<void> _downloadAndOpen(ChatMessage m) async {
    if (m.fileId == null) return;
    try {
      final dir = await _downloadsDir();
      // Already downloaded (same name and size, incl. "name (1).ext"
      // copies): open it directly instead of downloading again.
      final baseName = m.fileName ?? 'file';
      final dot = baseName.lastIndexOf('.');
      for (final e in dir.listSync()) {
        if (e is! File) continue;
        final name = e.path.split(Platform.pathSeparator).last;
        final sameName = name == baseName ||
            (dot > 0 &&
                name.startsWith('${baseName.substring(0, dot)} (') &&
                name.endsWith(')${baseName.substring(dot)}'));
        if (sameName && m.fileSize != null && e.lengthSync() == m.fileSize) {
          await Process.run('cmd', ['/c', 'start', '', e.path]);
          return;
        }
      }
      final bytes = await _api.download('/api/files/${m.fileId}');
      var target = File('${dir.path}${Platform.pathSeparator}${m.fileName ?? 'file'}');
      var n = 1;
      while (target.existsSync()) {
        final name = m.fileName ?? 'file';
        final dot = name.lastIndexOf('.');
        final renamed = dot > 0
            ? '${name.substring(0, dot)} ($n)${name.substring(dot)}'
            : '$name ($n)';
        target = File('${dir.path}${Platform.pathSeparator}$renamed');
        n++;
      }
      await target.writeAsBytes(bytes);
      await Process.run('cmd', ['/c', 'start', '', target.path]);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已保存到下载文件夹：${target.path.split(Platform.pathSeparator).last}')),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('下载失败，检查服务器连接')),
        );
      }
    }
  }

  Widget _bubbleContent(ChatMessage m, ColorScheme scheme) {
    if (m.kind == 'image' && m.fileId != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.network(
              '${widget.settings.server}/api/files/${m.fileId}',
              headers: {'Authorization': 'Bearer ${widget.settings.token}'},
              width: 320,
              cacheWidth: 960,
              fit: BoxFit.cover,
              errorBuilder: (context, error, stack) =>
                  const Padding(padding: EdgeInsets.all(12), child: Text('图片加载失败，点下方文件名下载')),
            ),
          ),
          const SizedBox(height: 6),
          InkWell(
            onTap: () => _downloadAndOpen(m),
            child: Text('${m.fileName ?? '图片'} · ${sizeLabel(m.fileSize ?? 0)}',
                style: TextStyle(fontSize: 12, color: scheme.primary)),
          ),
        ],
      );
    }
    if (m.kind == 'file' && m.fileId != null) {
      return InkWell(
        onTap: () => _downloadAndOpen(m),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.insert_drive_file_outlined, color: scheme.primary),
            const SizedBox(width: 10),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(m.fileName ?? '文件', style: const TextStyle(fontSize: 14)),
                  Text('${sizeLabel(m.fileSize ?? 0)} · 点击下载并打开',
                      style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
                ],
              ),
            ),
          ],
        ),
      );
    }
    return SelectableText(m.text, style: const TextStyle(fontSize: 15, height: 1.45));
  }

  String get _statusText {
    if (!_online) return '与服务器断开';
    if (widget.settings.provider == 'deepseek') {
      return 'DeepSeek · ${widget.settings.model}';
    }
    final seen = _lastBridgeSeen;
    if (seen == null) return '已连接，等待 Kevin 上线';
    final diff = DateTime.now().difference(seen);
    if (diff.inSeconds < 30) return 'Kevin 在线';
    if (diff.inMinutes < 60) return 'Kevin ${diff.inMinutes} 分钟前在线';
    return 'Kevin ${diff.inHours} 小时前在线';
  }

  String _timeLabel(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  PopupMenuItem<String> _checkItem(String value, String label, bool checked) {
    return PopupMenuItem<String>(
      value: value,
      child: Row(children: [
        Icon(checked ? Icons.check : Icons.check, size: 18,
            color: checked ? null : Colors.transparent),
        const SizedBox(width: 8),
        Text(label),
      ]),
    );
  }

  Widget _providerMenu() {
    final st = widget.settings;
    final isDs = st.provider == 'deepseek';
    return PopupMenuButton<String>(
      tooltip: '选择对话对象与模型',
      onSelected: (v) {
        setState(() {
          if (v == 'provider:kevin' || v == 'provider:deepseek') {
            st.provider = v.split(':')[1];
          } else if (v.startsWith('model:')) {
            st.model = v.substring(6);
            st.provider = 'deepseek';
          } else if (v.startsWith('effort:')) {
            st.effort = v.substring(7);
          } else if (v.startsWith('ctx:')) {
            st.contextTokens = int.parse(v.substring(4));
          }
        });
        st.save();
      },
      itemBuilder: (context) => [
        _checkItem('provider:kevin', 'Kevin', !isDs),
        _checkItem('provider:deepseek', 'DeepSeek', isDs),
      ],
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Text(isDs ? 'DeepSeek' : 'Kevin',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
        const Icon(Icons.arrow_drop_down),
      ]),
    );
  }


  Widget _dsChip(String label, List<(String, String)> options, String current,
      void Function(String) onPick) {
    return PopupMenuButton<String>(
      onSelected: (v) { setState(() => onPick(v)); widget.settings.save(); },
      itemBuilder: (context) => [
        for (final o in options) _checkItem(o.$1, o.$2, o.$1 == current),
      ],
      child: Chip(
        label: Text(label, style: const TextStyle(fontSize: 12)),
        avatar: const Icon(Icons.arrow_drop_down, size: 16),
        visualDensity: VisualDensity.compact,
      ),
    );
  }

  // DeepSeek-only settings, shown above the input box.
  Widget _dsSettingsBar(ColorScheme scheme) {
    final st = widget.settings;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Wrap(spacing: 8, runSpacing: 4, children: [
        _dsChip(
          st.model == 'deepseek-v4-pro' ? 'Pro（旗舰）' : 'Flash（快速）',
          [('deepseek-flash', 'DeepSeek Flash（快速）'),
           ('deepseek-v4-pro', 'DeepSeek Pro（旗舰）')],
          st.model, (v) => st.model = v),
        _dsChip(
          '思考：${st.effort == 'low' ? '低' : st.effort == 'max' ? '最高' : '高'}',
          [('low', '低'), ('high', '高'), ('max', '最高')],
          st.effort, (v) => st.effort = v),
        _dsChip(
          '上下文：${st.contextTokens >= 1000000 ? '1M' : '${st.contextTokens ~/ 1000}K'}',
          [('16000', '16K'), ('64000', '64K'),
           ('256000', '256K'), ('1000000', '1M')],
          '${st.contextTokens}',
          (v) => st.contextTokens = int.parse(v)),
        FilterChip(
          label: const Text('联网思考', style: TextStyle(fontSize: 12)),
          avatar: const Icon(Icons.language, size: 16),
          selected: st.webSearch,
          visualDensity: VisualDensity.compact,
          onSelected: (v) { setState(() => st.webSearch = v); st.save(); },
        ),
      ]),
    );
  }


  // Show the typing bubble while the latest user message has no reply yet.
  bool get _waitingReply {
    if (_messages.isEmpty) return false;
    final last = _messages.last;
    return last.isUser && last.answered != true;
  }

  Widget _typingBubble(ColorScheme scheme) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(16),
        ),
        child: const _TypingDots(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _providerMenu(),
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _online ? Colors.green : Colors.red,
                  ),
                ),
                const SizedBox(width: 6),
                Text(_statusText, style: const TextStyle(fontSize: 12)),
              ],
            ),
          ],
        ),
        actions: [
          IconButton(onPressed: _logout, icon: const Icon(Icons.logout), tooltip: '退出登录'),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _messages.isEmpty
                ? const Center(child: Text('发一条消息给 Kevin 吧'))
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    itemCount: _messages.length,
                    itemBuilder: (context, i) {
                      final m = _messages[i];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Column(
                          crossAxisAlignment:
                              m.isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                          children: [
                            Container(
                              constraints: BoxConstraints(
                                maxWidth: MediaQuery.of(context).size.width * 0.72,
                              ),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: m.isUser
                                    ? scheme.primaryContainer
                                    : scheme.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: _bubbleContent(m, scheme),
                            ),
                            const SizedBox(height: 3),
                            Text(
                                m.isUser
                                    ? _timeLabel(m.ts)
                                    : '${m.role == 'deepseek' ? 'DeepSeek' : 'Kevin'} · ${_timeLabel(m.ts)}',
                                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant)),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          if (_waitingReply) _typingBubble(scheme),
          const Divider(height: 1),
          if (widget.settings.provider == 'deepseek') _dsSettingsBar(scheme),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  onPressed: _sending ? null : _pickAndSend,
                  icon: const Icon(Icons.attach_file),
                  tooltip: '发送图片或文件',
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Focus(
                    onKeyEvent: (node, event) {
                      if (event is KeyDownEvent &&
                          event.logicalKey == LogicalKeyboardKey.keyV &&
                          HardwareKeyboard.instance.isControlPressed) {
                        _handlePaste();
                        return KeyEventResult.handled;
                      }
                      if (event is KeyDownEvent &&
                          event.logicalKey == LogicalKeyboardKey.enter &&
                          !HardwareKeyboard.instance.isShiftPressed) {
                        _send();
                        return KeyEventResult.handled;
                      }
                      return KeyEventResult.ignored;
                    },
                    child: TextField(
                      controller: _input,
                      focusNode: _inputFocus,
                      autofocus: true,
                      minLines: 1,
                      maxLines: 5,
                      decoration: const InputDecoration(
                        hintText: '输入消息，Enter 发送，Shift+Enter 换行',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.all(Radius.circular(20)),
                        ),
                        contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(onPressed: _sending ? null : _send, child: const Text('发送')),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// Three bouncing dots, like the Muse app typing indicator.
class _TypingDots extends StatefulWidget {
  const _TypingDots();
  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1200))
    ..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return AnimatedBuilder(
      animation: _c,
      builder: (context, _) => Row(mainAxisSize: MainAxisSize.min, children: [
        for (var i = 0; i < 3; i++) ...[
          if (i > 0) const SizedBox(width: 5),
          Transform.translate(
            offset: Offset(
                0, -4 * (0.5 + 0.5 * _wave(_c.value - i * 0.18))),
            child: Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
          ),
        ],
      ]),
    );
  }

  double _wave(double t) {
    final x = t - t.floorToDouble();
    return x < 0.5 ? (x * 2 - 0.5) * 2 : (1.5 - x * 2) * 2 - 1;
  }
}

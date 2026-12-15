import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

const httpPort = 53319;
const udpPort = 53320;
final navKey = GlobalKey<NavigatorState>();

const cyan = Color(0xFF22D3EE);
const blue = Color(0xFF3B82F6);
const purple = Color(0xFF7C5CF2);
const brandGradient = LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: [cyan, blue, purple],
);

String randomId() => List.generate(16, (_) => Random.secure().nextInt(16).toRadixString(16)).join();

void main() => runApp(MaterialApp(
      title: 'ATsend',
      navigatorKey: navKey,
      theme: ThemeData(colorSchemeSeed: blue, useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: blue, useMaterial3: true, brightness: Brightness.dark),
      home: const Home(),
    ));

class Peer {
  Peer(this.name, this.ip, this.seen);
  final String name, ip;
  final DateTime? seen; // null = added by hand
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final id = randomId();
  final name = Platform.isAndroid ? 'Android ${100 + Random().nextInt(900)}' : Platform.localHostname;
  final peers = <String, Peer>{};
  final offers = <String, List<String>>{};
  List<String> myIps = [];
  String status = '';
  double? progress; // null = idle
  bool sending = false;
  bool asking = false;

  void say(String s, {double? p}) {
    if (mounted) setState(() { status = s; progress = p; });
  }

  @override
  void initState() {
    super.initState();
    start().catchError((e) => say('Could not start: $e'));
  }

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.anyIPv4, httpPort);
    server.listen((r) => handle(r).catchError((e) => say('Error: $e')));

    final udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, udpPort, reuseAddress: true);
    udp.broadcastEnabled = true;
    udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = udp.receive();
      if (d == null) return;
      try {
        final m = jsonDecode(utf8.decode(d.data));
        if (m['app'] != 'atsend' || m['id'] == id) return;
        setState(() => peers[d.address.address] = Peer('${m['name']}', d.address.address, DateTime.now()));
      } catch (_) {}
    });

    Future<void> announce() async {
      final list = await NetworkInterface.list(type: InternetAddressType.IPv4);
      final ips = [for (final i in list) for (final a in i.addresses) a.address];
      final data = utf8.encode(jsonEncode({'app': 'atsend', 'id': id, 'name': name}));
      final targets = {'255.255.255.255', for (final ip in ips) '${ip.substring(0, ip.lastIndexOf('.'))}.255'};
      for (final t in targets) {
        try { udp.send(data, InternetAddress(t), udpPort); } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        myIps = ips;
        peers.removeWhere((_, p) => p.seen != null && DateTime.now().difference(p.seen!).inSeconds > 8);
      });
    }

    await announce();
    Timer.periodic(const Duration(seconds: 2), (_) => announce().catchError((_) {}));
  }

  Future<Directory> saveDir() async {
    final base = Platform.isAndroid ? '/storage/emulated/0/Download' : '${Platform.environment['USERPROFILE']}\\Downloads';
    try {
      return await Directory('$base${Platform.pathSeparator}ATsend').create(recursive: true);
    } catch (_) {
      return Directory.systemTemp.createTemp('atsend');
    }
  }

  Future<void> handle(HttpRequest r) async {
    final res = r.response;
    if (r.uri.path == '/offer') {
      final m = jsonDecode(await utf8.decoder.bind(r).join());
      final files = List<String>.from(m['files']);
      var yes = false;
      if (!asking) {
        asking = true;
        yes = await showDialog<bool>(
              context: navKey.currentContext!,
              barrierDismissible: false,
              builder: (c) => AlertDialog(
                title: Text("${m['from']} wants to send files"),
                content: SingleChildScrollView(child: Text(files.join('\n'))),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Decline')),
                  FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Accept')),
                ],
              ),
            ) ??
            false;
        asking = false;
      }
      if (yes) {
        final token = randomId();
        offers[token] = files;
        res.write(token);
      } else {
        res.statusCode = 403;
      }
    } else if (r.uri.path == '/upload') {
      final files = offers[r.uri.queryParameters['token']];
      final i = int.tryParse(r.uri.queryParameters['i'] ?? '');
      if (files == null || i == null || i < 0 || i >= files.length) {
        res.statusCode = 403;
      } else {
        var safe = files[i].replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
        if (safe.isEmpty || safe == '.' || safe == '..') safe = 'file';
        final dir = await saveDir();
        var file = File('${dir.path}${Platform.pathSeparator}$safe');
        for (var n = 1; await file.exists(); n++) {
          file = File('${dir.path}${Platform.pathSeparator}($n) $safe');
        }
        say('Receiving: $safe');
        final sink = file.openWrite();
        try {
          await sink.addStream(r);
          await sink.close();
          if (await file.length() != r.contentLength) throw const FileSystemException('Incomplete');
          say('Saved: ${file.path}');
        } catch (_) {
          await sink.close().catchError((_) {});
          if (await file.exists()) await file.delete();
          say('Could not receive: $safe');
          res.statusCode = 500;
        }
      }
    } else {
      res.statusCode = 404;
    }
    await res.close();
  }

  Future<void> send(Peer p) async {
    final picked = await FilePicker.pickFiles(allowMultiple: true);
    if (picked == null) return;
    final files = picked.files.where((f) => f.path != null).toList();
    setState(() => sending = true);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    Uri url(String path, [Map<String, String>? q]) =>
        Uri(scheme: 'http', host: p.ip, port: httpPort, path: path, queryParameters: q);
    try {
      say('Waiting for ${p.name} to accept…');
      final offer = await client.postUrl(url('/offer'));
      offer.add(utf8.encode(jsonEncode({'from': name, 'files': [for (final f in files) f.name]})));
      final answer = await offer.close();
      final token = await utf8.decoder.bind(answer).join();
      if (answer.statusCode != 200) {
        say('${p.name} declined the files.');
        return;
      }
      for (var i = 0; i < files.length; i++) {
        final file = File(files[i].path!);
        final total = await file.length();
        var done = 0, shown = -1;
        final req = await client.postUrl(url('/upload', {'token': token, 'i': '$i'}));
        req.contentLength = total;
        await req.addStream(file.openRead().map((chunk) {
          done += chunk.length;
          final pct = total == 0 ? 100 : done * 100 ~/ total;
          if (pct != shown) { shown = pct; say('${files[i].name}', p: pct / 100); }
          return chunk;
        }));
        final res = await req.close();
        await res.drain();
        if (res.statusCode != 200) throw const HttpException('Upload failed');
      }
      say('Sent ✅');
    } catch (e) {
      say('Could not send. Check that both devices are on the same Wi-Fi.');
    } finally {
      client.close();
      if (mounted) setState(() { sending = false; progress = null; });
    }
  }

  void addByIp(String raw) {
    final ip = raw.trim();
    if (InternetAddress.tryParse(ip) == null) {
      say('That doesn\'t look like a valid IP.');
      return;
    }
    setState(() => peers[ip] = Peer(ip, ip, null));
  }

  Future<void> showMyQr() => showDialog(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Scan to connect'),
          content: SizedBox(
            width: 220, height: 220,
            child: myIps.isEmpty
                ? const Center(child: Text('No network yet'))
                : QrImageView(data: 'atsend://${myIps.first}'),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('Close'))],
        ),
      );

  Future<void> scanQr() async {
    if (!Platform.isAndroid) return;
    final ip = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const ScanPage()));
    if (ip != null) addByIp(ip);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      body: CustomScrollView(slivers: [
        SliverAppBar(
          pinned: true,
          expandedHeight: 150,
          flexibleSpace: FlexibleSpaceBar(
            background: Container(
              decoration: const BoxDecoration(gradient: brandGradient),
              padding: const EdgeInsets.fromLTRB(20, 56, 20, 16),
              alignment: Alignment.bottomLeft,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('ATsend', style: TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.bold)),
                Text('$name  ·  ${myIps.isEmpty ? '…' : myIps.first}',
                    style: Colors.white.withValues(alpha: .9).let((c) => TextStyle(color: c, fontSize: 13))),
              ]),
            ),
          ),
          actions: [
            IconButton(icon: const Icon(Icons.qr_code, color: Colors.white), onPressed: showMyQr, tooltip: 'Show my QR'),
            if (Platform.isAndroid)
              IconButton(icon: const Icon(Icons.qr_code_scanner, color: Colors.white), onPressed: scanQr, tooltip: 'Scan a code'),
          ],
        ),
        SliverPadding(
          padding: const EdgeInsets.all(16),
          sliver: SliverList(delegate: SliverChildListDelegate([
            if (peers.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Text('Looking for nearby devices…', style: TextStyle(color: Colors.grey)),
              ),
            for (final p in peers.values)
              Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: ListTile(
                  leading: Container(
                    width: 40, height: 40,
                    decoration: const BoxDecoration(gradient: brandGradient, shape: BoxShape.circle),
                    child: const Icon(Icons.devices, color: Colors.white, size: 20),
                  ),
                  title: Text(p.name),
                  subtitle: Text(p.ip),
                  trailing: const Icon(Icons.send_rounded),
                  enabled: !sending,
                  onTap: () => send(p),
                ),
              ),
            const SizedBox(height: 8),
            TextField(
              decoration: const InputDecoration(
                labelText: "Not listed? Enter the other device's IP",
                border: OutlineInputBorder(),
                prefixIcon: Icon(Icons.wifi),
              ),
              onSubmitted: addByIp,
            ),
            if (progress != null) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: progress, borderRadius: BorderRadius.circular(8)),
            ],
            if (status.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(status, style: TextStyle(color: dark ? Colors.grey[300] : Colors.grey[700])),
            ],
          ])),
        ),
      ]),
    );
  }
}

extension _Let<T> on T {
  R let<R>(R Function(T) f) => f(this);
}

class ScanPage extends StatelessWidget {
  const ScanPage({super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Scan a code')),
        body: MobileScanner(onDetect: (capture) {
          if (capture.barcodes.isEmpty) return;
          final raw = capture.barcodes.first.rawValue;
          if (raw == null) return;
          final ip = raw.replaceFirst('atsend://', '');
          Navigator.pop(context, ip);
        }),
      );
}

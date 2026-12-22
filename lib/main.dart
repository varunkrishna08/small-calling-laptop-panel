import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'firebase_options.dart';

const mainColor = Color(0xFF1F4E79);
const backColor = Color(0xFFEEF4FA);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'Phone control',
    theme: ThemeData(
      colorSchemeSeed: mainColor,
      scaffoldBackgroundColor: backColor,
    ),
    home: StreamBuilder<User?>(
      stream: FirebaseAuth.instance.authStateChanges(),
      builder: (context, snap) {
        final user = snap.data;
        return user == null ? const LoginPage() : PanelPage(user: user);
      },
    ),
  ));
}

class LoginPage extends StatelessWidget {
  const LoginPage({super.key});

  Future<void> _signIn(BuildContext context) async {
    try {
      await FirebaseAuth.instance.signInWithPopup(GoogleAuthProvider());
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Sign-in failed: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.phone_forwarded, size: 64, color: mainColor),
            const SizedBox(height: 16),
            const Text('Phone control',
                style: TextStyle(fontSize: 30, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Sign in with the same Google account as your phone'),
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: () => _signIn(context),
              icon: const Icon(Icons.account_circle),
              label: const Text('Continue with Google'),
            ),
          ],
        ),
      ),
    );
  }
}

class PanelPage extends StatefulWidget {
  final User user;
  const PanelPage({super.key, required this.user});

  @override
  State<PanelPage> createState() => _PanelPageState();
}

class _PanelPageState extends State<PanelPage> {
  final _box = TextEditingController();
  late final _userDoc =
      FirebaseFirestore.instance.collection('users').doc(widget.user.uid);

  // ---------- Voice input ----------
  final _speech = SpeechToText();
  bool _speechReady = false;
  bool _listening = false;

  void _toast(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _toggleMic() async {
    if (_listening) {
      await _speech.stop();
      setState(() => _listening = false);
      return;
    }
    if (!_speechReady) {
      _speechReady = await _speech.initialize(
        onStatus: (status) {
          if (status == 'done' || status == 'notListening') {
            if (mounted) setState(() => _listening = false);
          }
        },
        onError: (error) {
          if (!mounted) return;
          setState(() => _listening = false);
          _toast('Microphone problem: ${error.errorMsg}');
        },
      );
    }
    if (!_speechReady) {
      _toast('Voice input is not available. Use Chrome and allow the microphone.');
      return;
    }
    setState(() => _listening = true);
    await _speech.listen(
      onResult: (result) {
        setState(() => _box.text = result.recognizedWords);
        if (result.finalResult) _handleSpoken(result.recognizedWords);
      },
      listenFor: const Duration(seconds: 10),
      pauseFor: const Duration(seconds: 2),
    );
  }

  // Only act on sentences like "call Balaji", so random speech never dials.
  void _handleSpoken(String words) {
    final text = words.trim().toLowerCase();
    if (RegExp(r'^(call|dial|phone)\s+\S').hasMatch(text)) {
      _send();
    } else if (text.isNotEmpty) {
      _toast('I heard "$words". Say: call <name>');
    }
  }

  // ---------- Incoming calls ----------
  final _tts = FlutterTts();
  String? _announcedId;
  String? _answeredId;

  Future<bool> _initSpeech() async {
    if (_speechReady) return true;
    _speechReady = await _speech.initialize(
      onStatus: (status) {
        if (status == 'done' || status == 'notListening') {
          if (mounted) setState(() => _listening = false);
        }
      },
      onError: (error) {
        if (mounted) setState(() => _listening = false);
      },
    );
    return _speechReady;
  }

  // Speaks who is calling, then listens for "accept" or "decline".
  Future<void> _announce(String id, String who) async {
    if (_announcedId == id) return;
    _announcedId = id;
    try {
      await _tts.awaitSpeakCompletion(true);
      await _tts.speak('$who is calling. Say accept or decline.');
    } catch (_) {}
    if (_answeredId == id || !await _initSpeech()) return;
    if (_listening) await _speech.stop();
    if (mounted) setState(() => _listening = true);
    await _speech.listen(
      onResult: (r) => _decide(id, r.recognizedWords),
      listenFor: const Duration(seconds: 20),
      pauseFor: const Duration(seconds: 6),
    );
  }

  void _decide(String id, String words) {
    if (_answeredId == id) return;
    final w = words.toLowerCase();
    final yes = RegExp(r'\b(accept|answer|attend|pick|yes)\b').hasMatch(w);
    final no = RegExp(r'\b(decline|reject|cut|ignore|busy|no)\b').hasMatch(w);
    // If both kinds of word are heard, it may be the laptop's own voice.
    if (yes == no) return;
    _answerCall(id, yes ? 'accept' : 'decline');
  }

  Future<void> _answerCall(String id, String action) async {
    if (_answeredId == id) return;
    _answeredId = id;
    await _speech.stop();
    if (mounted) setState(() => _listening = false);
    await _userDoc.collection('calls').doc(id).update({'action': action});
  }

  Widget _incomingCallCard() {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _userDoc
          .collection('calls')
          .where('state', isEqualTo: 'ringing')
          .snapshots(),
      builder: (context, snap) {
        // Ignore old calls that were never closed.
        final fresh = (snap.data?.docs ?? []).where((d) {
          final t = (d.data()['createdAt'] as Timestamp?)?.toDate() ??
              DateTime.now();
          return DateTime.now().difference(t).inSeconds < 60;
        }).toList();
        if (fresh.isEmpty) return const SizedBox.shrink();
        final doc = fresh.first;
        final d = doc.data();
        final name = '${d['name'] ?? ''}';
        final number = '${d['number'] ?? ''}';
        final who = name.isNotEmpty
            ? name
            : (number.isNotEmpty ? number : 'Unknown number');
        WidgetsBinding.instance
            .addPostFrameCallback((_) => _announce(doc.id, who));
        final action = d['action'];
        return Card(
          color: Colors.green.shade50,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.ring_volume, color: Colors.green),
                  title: Text('$who is calling'),
                  subtitle: Text(number.isEmpty ? 'Number hidden' : number),
                ),
                if (action != null)
                  Text(action == 'accept' ? 'Accepting…' : 'Declining…')
                else
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                            backgroundColor: Colors.green),
                        onPressed: () => _answerCall(doc.id, 'accept'),
                        icon: const Icon(Icons.call),
                        label: const Text('Accept'),
                      ),
                      const SizedBox(width: 16),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                            backgroundColor: Colors.red),
                        onPressed: () => _answerCall(doc.id, 'decline'),
                        icon: const Icon(Icons.call_end),
                        label: const Text('Decline'),
                      ),
                    ],
                  ),
                if (d['error'] != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text('Phone could not do that: ${d['error']}'),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  // Turns "call friend" into a command that the phone picks up.
  Future<void> _send() async {
    final text = _box.text.trim();
    if (text.isEmpty) return;
    var name = text.toLowerCase();
    for (final word in ['call ', 'phone ', 'dial ']) {
      if (name.startsWith(word)) {
        name = name.substring(word.length);
        break;
      }
    }
    await _userDoc.collection('commands').add({
      'text': text,
      'name': name.trim(),
      'status': 'pending',
      'createdAt': FieldValue.serverTimestamp(),
    });
    _box.clear();
  }

  String _time(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    final hour = t.hour % 12 == 0 ? 12 : t.hour % 12;
    final ampm = t.hour < 12 ? 'AM' : 'PM';
    return '$hour:${two(t.minute)}:${two(t.second)} $ampm';
  }

  String _statusText(Map<String, dynamic> c) {
    switch (c['status']) {
      case 'pending':
        return 'Sending to your phone…';
      case 'calling':
        return 'Calling ${c['contact'] ?? ''}';
      case 'ended':
        final t = (c['endedAt'] as Timestamp?)?.toDate();
        final who = c['contact'] ?? '';
        return t == null
            ? 'Call with $who ended'
            : 'Call with $who ended at ${_time(t)}';
      case 'not found':
        return 'No contact with that name';
      case 'expired':
        return 'Expired: the phone did not respond in time';
      default:
        return '${c['status']}';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: backColor,
        title: const Text('Phone control'),
        actions: [
          TextButton.icon(
            onPressed: () => FirebaseAuth.instance.signOut(),
            icon: const Icon(Icons.logout),
            label: const Text('Sign out'),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                stream: _userDoc.snapshots(),
                builder: (context, snap) {
                  final d = snap.data?.data() ?? {};
                  final linked = d['phoneLinked'] == true;
                  return Card(
                    child: ListTile(
                      leading: Icon(
                        linked ? Icons.check_circle : Icons.warning_amber,
                        color: linked ? Colors.green : Colors.orange,
                      ),
                      title: Text(linked
                          ? 'Phone linked: ${d['linkedPhone'] ?? ''}'
                          : 'Phone not linked yet'),
                      subtitle: Text(linked
                          ? 'Keep the app open on your phone.'
                          : 'Finish step 3 in the phone app.'),
                    ),
                  );
                },
              ),
              _incomingCallCard(),
              const SizedBox(height: 16),
              TextField(
                controller: _box,
                onSubmitted: (_) => _send(),
                decoration: InputDecoration(
                  hintText: 'Type: call friend',
                  filled: true,
                  fillColor: Colors.white,
                  prefixIcon: const Icon(Icons.call),
                  suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: _listening ? 'Stop listening' : 'Speak',
                        icon: Icon(
                          _listening ? Icons.mic : Icons.mic_none,
                          color: _listening ? Colors.red : null,
                        ),
                        onPressed: _toggleMic,
                      ),
                      IconButton(
                        icon: const Icon(Icons.send),
                        onPressed: _send,
                      ),
                    ],
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
              if (_listening)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: Text('Listening… say: call <name>'),
                ),
              const SizedBox(height: 24),
              const Text('Recent commands',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: _userDoc
                    .collection('commands')
                    .orderBy('createdAt', descending: true)
                    .limit(10)
                    .snapshots(),
                builder: (context, snap) {
                  final docs = snap.data?.docs ?? [];
                  if (docs.isEmpty) {
                    return const Text('Nothing yet. Type a command above.');
                  }
                  return Column(
                    children: [
                      for (final doc in docs)
                        Card(
                          child: ListTile(
                            title: Text('${doc.data()['text'] ?? ''}'),
                            subtitle: Text(_statusText(doc.data())),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

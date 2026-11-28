// lib/app/modules/blowmusic/views/bm_tv_view.dart
//
// Blow TV : chaîne 24h/24 pilotée par la grille de programmation du backend.
//
// Le backend ne diffuse rien : il indique QUELLE vidéo doit passer maintenant et À QUELLE
// POSITION (GET /blowmusic/tv/now). Ce widget lit cette vidéo au bon endroit : tous les
// spectateurs voient la même chose au même moment. Il précharge l'élément suivant pour
// enchaîner sans coupure, se recale tout seul (dérive, retour d'arrière-plan, changement de
// grille) et affiche la suite + le programme du jour. Pendant un créneau live OBS, c'est le
// flux live habituel de l'onglet qui prend le relais (ce widget n'est affiché que sans direct).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:video_player/video_player.dart';

import 'package:grand_public_v2/app/components/live_fullscreen_page.dart';
import 'package:grand_public_v2/app/components/vinyl_disc.dart';
import 'package:grand_public_v2/app/services/dio.services.dart';

import '../controllers/blowmusic_controller.dart';

class BmTvView extends StatefulWidget {
  final Color accent;
  final Color fg;
  const BmTvView({super.key, required this.accent, required this.fg});

  @override
  State<BmTvView> createState() => _BmTvViewState();
}

class _BmTvViewState extends State<BmTvView> with WidgetsBindingObserver {
  Map<String, dynamic>? _now;
  bool _loaded = false;
  bool _failed = false;
  String? _playError;

  VideoPlayerController? _c;
  String? _curKey;
  VideoPlayerController? _nextC;
  String? _nextKey;

  int _token = 0; // invalide les chargements devenus obsolètes
  bool _disposed = false;
  bool _ended = false;
  bool _muted = false;
  bool _fs = false;
  DateTime _fetchedAt = DateTime.now();

  Timer? _poll;
  Timer? _switch;
  Timer? _preload;
  Timer? _clock;
  final ValueNotifier<int> _tick = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    _poll = Timer.periodic(const Duration(seconds: 30), (_) => _refresh());
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_disposed) _tick.value++;
    });
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _switch?.cancel();
    _preload?.cancel();
    _clock?.cancel();
    _c?.dispose();
    _nextC?.dispose();
    _tick.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Retour au premier plan : on se recale sur le direct de la chaîne.
    if (state == AppLifecycleState.resumed) _refresh();
  }

  // ───────────────────────── Synchronisation ─────────────────────────

  Future<void> _refresh() async {
    if (_disposed) return;
    try {
      final res = await RequestService().get('/blowmusic/tv/now');
      final raw = res.data?['data'];
      if (_disposed || !mounted) return;
      final data = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
      _fetchedAt = DateTime.now();
      setState(() {
        _now = data;
        _loaded = true;
        _failed = false;
      });
      await _apply(data);
    } catch (_) {
      if (_disposed || !mounted) return;
      setState(() {
        _loaded = true;
        _failed = _c == null;
      });
      _switch?.cancel();
      _switch = Timer(const Duration(seconds: 6), _refresh);
    }
  }

  Future<void> _apply(Map<String, dynamic> d) async {
    _switch?.cancel();
    _preload?.cancel();

    if (d['enabled'] == false) {
      await _drop();
      return;
    }
    final item = d['item'];
    if (item is! Map) {
      await _drop();
      _switch = Timer(const Duration(seconds: 20), _refresh);
      return;
    }

    final it = Map<String, dynamic>.from(item);
    final key = '${it['type']}_${it['id']}';
    final offset = (it['offset'] as num?)?.toInt() ?? 0;
    final c = _c;

    if (c != null && _curKey == key && c.value.isInitialized) {
      if (!_ended) {
        final pos = c.value.position.inSeconds;
        if ((pos - offset).abs() > 6) await c.seekTo(Duration(seconds: offset));
        if (!c.value.isPlaying) await c.play();
      }
    } else {
      final ok = await _load(it, offset);
      if (!ok) return; // un nouvel essai est déjà programmé
    }
    _schedule(d);
  }

  void _schedule(Map<String, dynamic> d) {
    _switch?.cancel();
    _preload?.cancel();
    final endsIn = (d['ends_in'] as num?)?.toInt() ?? 30;
    final remaining = endsIn - DateTime.now().difference(_fetchedAt).inSeconds;
    final wait = remaining < 1 ? 1 : remaining;
    _switch = Timer(Duration(seconds: wait), _advance);

    final nx = d['next'];
    if (nx is Map && wait > 12) {
      final nextMap = Map<String, dynamic>.from(nx);
      _preload = Timer(Duration(seconds: wait - 10), () => _prepareNext(nextMap));
    }
  }

  /// Précharge l'élément suivant pour enchaîner sans coupure.
  Future<void> _prepareNext(Map<String, dynamic> nx) async {
    if (_disposed) return;
    final key = '${nx['type']}_${nx['id']}';
    final url = (nx['url'] ?? '').toString();
    if (url.isEmpty || _nextKey == key) return;
    final my = _token;
    VideoPlayerController? ctl;
    try {
      ctl = VideoPlayerController.networkUrl(Uri.parse(url));
      await ctl.initialize();
      final off = (nx['offset'] as num?)?.toInt() ?? 0;
      if (off > 0) await ctl.seekTo(Duration(seconds: off));
      await ctl.setLooping(false);
      await ctl.setVolume(_muted ? 0 : 1);
      if (_disposed || my != _token) {
        await ctl.dispose();
        return;
      }
      final old = _nextC;
      _nextC = ctl;
      _nextKey = key;
      old?.dispose();
    } catch (_) {
      try {
        await ctl?.dispose();
      } catch (_) {}
    }
  }

  /// Fin de l'élément : bascule sur le suivant (préchargé si possible), puis se recale sur le serveur.
  Future<void> _advance() async {
    if (_disposed) return;
    final nx = _now?['next'];
    final n = _nextC;
    if (nx is Map && n != null && _nextKey == '${nx['type']}_${nx['id']}' && n.value.isInitialized) {
      final old = _c;
      _nextC = null;
      _wire(n);
      _c = n;
      _curKey = _nextKey;
      _nextKey = null;
      _ended = false;
      try {
        if (_fs) {
          Get.back();
          _fs = false;
        }
        await n.play();
      } catch (_) {}
      if (mounted) setState(() => _playError = null);
      WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
    }
    await _refresh();
  }

  Future<bool> _load(Map<String, dynamic> it, int offset) async {
    final url = (it['url'] ?? '').toString();
    if (url.isEmpty) return false;
    final my = ++_token;
    VideoPlayerController? ctl;
    try {
      // Un seul son à la fois : on met en pause une éventuelle lecture Blowmusic en cours.
      try {
        Get.find<BlowMusicController>().videoPlayerController?.pause();
      } catch (_) {}

      ctl = VideoPlayerController.networkUrl(Uri.parse(url));
      await ctl.initialize();
      if (_disposed || my != _token) {
        await ctl.dispose();
        return false;
      }
      final dur = ctl.value.duration.inSeconds;
      if (dur > 0 && offset >= dur - 1) {
        // Durée annoncée trop longue : cet élément est déjà fini, on se recale dans quelques secondes.
        await ctl.dispose();
        _switch?.cancel();
        _switch = Timer(const Duration(seconds: 3), _refresh);
        return false;
      }
      await ctl.setLooping(false);
      await ctl.setVolume(_muted ? 0 : 1);
      if (offset > 0) await ctl.seekTo(Duration(seconds: offset));
      await ctl.play();
      _wire(ctl);

      final old = _c;
      if (_fs) {
        Get.back();
        _fs = false;
      }
      _c = ctl;
      _curKey = '${it['type']}_${it['id']}';
      _ended = false;
      if (mounted) setState(() => _playError = null);
      WidgetsBinding.instance.addPostFrameCallback((_) => old?.dispose());
      _reportDuration(it, dur);
      return true;
    } catch (_) {
      try {
        await ctl?.dispose();
      } catch (_) {}
      if (_disposed || my != _token) return false;
      if (mounted) setState(() => _playError = 'Lecture impossible pour le moment. Nouvelle tentative…');
      _switch?.cancel();
      _switch = Timer(const Duration(seconds: 8), _refresh);
      return false;
    }
  }

  /// Si la vidéo se termine avant l'heure prévue (durée annoncée trop longue), on passe à la suite.
  void _wire(VideoPlayerController c) {
    c.addListener(() {
      if (_disposed || _c != c || _ended) return;
      final v = c.value;
      if (v.isInitialized &&
          v.duration.inMilliseconds > 0 &&
          v.position >= v.duration - const Duration(milliseconds: 400)) {
        _ended = true;
        _advance();
      }
    });
  }

  Future<void> _drop() async {
    _token++;
    final old = _c;
    final nx = _nextC;
    _c = null;
    _nextC = null;
    _curKey = null;
    _nextKey = null;
    if (mounted) setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      old?.dispose();
      nx?.dispose();
    });
  }

  /// La grille corrige ses propres durées : le lecteur remonte la vraie durée d'une vidéo dont la durée était inconnue.
  Future<void> _reportDuration(Map<String, dynamic> it, int dur) async {
    if (it['duration_known'] == true || dur < 5) return;
    try {
      await RequestService().post(
        '/blowmusic/tv/duration',
        data: {'type': it['type'], 'id': it['id'], 'duration': dur},
      );
    } catch (_) {}
  }

  void _toggleMute() {
    setState(() => _muted = !_muted);
    _c?.setVolume(_muted ? 0 : 1);
  }

  void _fullscreen() {
    final c = _c;
    if (c == null || !c.value.isInitialized) return;
    _fs = true;
    final title = (_now?['item']?['title'] ?? 'Blow TV').toString();
    Get.to(
      () => LiveFullscreenPage(controller: c, title: title, isLive: true),
      transition: Transition.fade,
      fullscreenDialog: true,
    )?.then((_) => _fs = false);
  }

  // ───────────────────────── Affichage ─────────────────────────

  static String _hm(num ts) {
    final d = DateTime.fromMillisecondsSinceEpoch(ts.toInt() * 1000);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  static String _mmss(int s) {
    if (s < 0) s = 0;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final r = s % 60;
    final mm = m.toString().padLeft(2, '0');
    final ss = r.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  static String _in(int s) {
    if (s < 60) return 'dans moins d\'une minute';
    final m = s ~/ 60;
    if (m < 60) return 'dans $m min';
    final h = m ~/ 60;
    final rest = m % 60;
    return rest == 0 ? 'dans $h h' : 'dans $h h ${rest.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final fg = widget.fg;
    final accent = widget.accent;

    if (!_loaded) return const Center(child: CircularProgressIndicator());

    final d = _now;
    if (d == null) {
      return _message(
        icon: Icons.wifi_off_rounded,
        text: 'Impossible de charger la chaîne. Tirez pour réessayer.',
      );
    }
    if (d['enabled'] == false) {
      return _message(
        icon: Icons.tv_off_rounded,
        text: 'Aucun direct pour le moment. La chaîne Blow TV 24h/24 n\'est pas encore activée.',
      );
    }
    if (d['item'] is! Map && d['live_window'] is! Map) {
      return _message(
        icon: Icons.video_library_outlined,
        text: 'Blow TV est activée mais aucune vidéo n\'est programmée pour le moment. Revenez bientôt.',
      );
    }

    final item = d['item'] is Map ? Map<String, dynamic>.from(d['item'] as Map) : null;
    final next = d['next'] is Map ? Map<String, dynamic>.from(d['next'] as Map) : null;
    final liveWin = d['live_window'] is Map ? Map<String, dynamic>.from(d['live_window'] as Map) : null;
    final nextLive = d['next_live'] is Map ? Map<String, dynamic>.from(d['next_live'] as Map) : null;
    final upcoming = (d['upcoming'] as List<dynamic>? ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    final channel = (d['title'] ?? 'Blow TV').toString();

    return RefreshIndicator(
      onRefresh: _refresh,
      child: SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            _stage(item),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(color: accent, borderRadius: BorderRadius.circular(8)),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.live_tv_rounded, size: 14, color: Colors.white),
                      const SizedBox(width: 5),
                      Text(
                        channel.toUpperCase(),
                        style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: .6),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(color: accent.withOpacity(.12), borderRadius: BorderRadius.circular(8)),
                  child: Text(
                    'En continu 24h/24',
                    style: TextStyle(color: accent, fontSize: 11, fontWeight: FontWeight.w700),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              (item?['title'] ?? 'Programme à venir').toString(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(color: fg, fontSize: 22, fontWeight: FontWeight.w800),
            ),
            if ((item?['artist'] ?? '').toString().isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  item!['artist'].toString(),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: fg.withOpacity(.6), fontSize: 14),
                ),
              ),
            if (item != null) _progress(item, accent, fg),
            const SizedBox(height: 16),
            if (liveWin != null)
              _banner(
                icon: Icons.sensors_rounded,
                title: 'Direct : ${liveWin['title']}',
                text: 'Il démarre automatiquement dès que le signal est reçu. Restez sur cet écran.',
                accent: accent,
                fg: fg,
              )
            else if (nextLive != null && ((nextLive['starts_in'] as num?)?.toInt() ?? 999999) < 86400)
              _banner(
                icon: Icons.event_rounded,
                title: 'Prochain direct : ${nextLive['title']}',
                text: 'À ${_hm(nextLive['start'] as num)} · ${_in((nextLive['starts_in'] as num).toInt())}',
                accent: accent,
                fg: fg,
              ),
            if (next != null) ...[
              const SizedBox(height: 10),
              _nextCard(next, d, accent, fg),
            ],
            if (upcoming.isNotEmpty) ...[
              const SizedBox(height: 18),
              Align(
                alignment: Alignment.centerLeft,
                child: Text('Au programme', style: TextStyle(color: fg, fontWeight: FontWeight.w800, fontSize: 16)),
              ),
              const SizedBox(height: 8),
              for (final u in upcoming) _upcomingRow(u, accent, fg),
            ],
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: () => _openSchedule(context, accent, fg),
              icon: Icon(Icons.calendar_month_rounded, color: accent),
              label: Text('Programme de la journée', style: TextStyle(color: accent, fontWeight: FontWeight.w800)),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Widget _message({required IconData icon, required String text}) {
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 120),
          Icon(icon, size: 48, color: widget.fg.withOpacity(.35)),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(text, textAlign: TextAlign.center, style: TextStyle(color: widget.fg.withOpacity(.6), fontSize: 14)),
          ),
        ],
      ),
    );
  }

  Widget _stage(Map<String, dynamic>? item) {
    final c = _c;
    final ready = c != null && c.value.isInitialized;
    final isAudio = item?['media_type'] == 'audio';

    if (ready && isAudio) {
      return SizedBox(
        height: 220,
        child: Center(
          child: VinylDisc(
            size: 160,
            playing: true,
            accent: widget.accent,
            coverUrl: (item?['thumbnail'] ?? '').toString().isEmpty ? null : item!['thumbnail'].toString(),
            isCoverUrlAvailable: (item?['thumbnail'] ?? '').toString().isNotEmpty,
            fallbackIcon: Icons.graphic_eq_rounded,
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(.35), blurRadius: 24, offset: const Offset(0, 10))],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: AspectRatio(
          aspectRatio: (ready && c!.value.aspectRatio > 0) ? c!.value.aspectRatio : 16 / 9,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Container(
                color: Colors.black,
                child: ready
                    ? VideoPlayer(c!)
                    : Center(
                        child: _playError != null
                            ? Padding(
                                padding: const EdgeInsets.all(16),
                                child: Text(_playError!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13)),
                              )
                            : const CircularProgressIndicator(color: Colors.white),
                      ),
              ),
              const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.center,
                    colors: [Color(0xAA000000), Colors.transparent],
                  ),
                ),
              ),
              if (ready)
                Positioned(
                  right: 4,
                  bottom: 2,
                  child: Row(
                    children: [
                      IconButton(
                        icon: Icon(
                          _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                          color: Colors.white,
                          size: 26,
                          shadows: const [Shadow(blurRadius: 6, color: Colors.black87)],
                        ),
                        onPressed: _toggleMute,
                      ),
                      IconButton(
                        icon: const Icon(
                          Icons.fullscreen_rounded,
                          color: Colors.white,
                          size: 30,
                          shadows: [Shadow(blurRadius: 6, color: Colors.black87)],
                        ),
                        onPressed: _fullscreen,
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

  /// Barre de progression de la vidéo en cours (calculée localement, mise à jour chaque seconde).
  Widget _progress(Map<String, dynamic> item, Color accent, Color fg) {
    final dur = (item['duration'] as num?)?.toInt() ?? 0;
    final offset = (item['offset'] as num?)?.toInt() ?? 0;
    if (dur <= 0) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: ValueListenableBuilder<int>(
        valueListenable: _tick,
        builder: (_, __, ___) {
          final el = (offset + DateTime.now().difference(_fetchedAt).inSeconds).clamp(0, dur).toInt();
          return Column(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: el / dur,
                  minHeight: 4,
                  color: accent,
                  backgroundColor: fg.withOpacity(.1),
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(_mmss(el), style: TextStyle(color: fg.withOpacity(.5), fontSize: 11)),
                  Text('-${_mmss(dur - el)}', style: TextStyle(color: fg.withOpacity(.5), fontSize: 11)),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _banner({
    required IconData icon,
    required String title,
    required String text,
    required Color accent,
    required Color fg,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        gradient: LinearGradient(colors: [accent, Color.lerp(accent, const Color(0xFF7C3AED), .55)!]),
      ),
      child: Row(
        children: [
          Icon(icon, color: Colors.white, size: 26),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 14)),
                const SizedBox(height: 2),
                Text(text, style: const TextStyle(color: Colors.white70, fontSize: 12)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _nextCard(Map<String, dynamic> next, Map<String, dynamic> d, Color accent, Color fg) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final card = isDark ? const Color(0xFF1B1722) : Colors.white;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: card, borderRadius: BorderRadius.circular(16)),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(color: accent.withOpacity(.14), borderRadius: BorderRadius.circular(10)),
            child: Icon(Icons.skip_next_rounded, color: accent, size: 20),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('À suivre', style: TextStyle(color: fg.withOpacity(.5), fontSize: 11, fontWeight: FontWeight.w700)),
                Text(
                  (next['title'] ?? '').toString(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: fg, fontWeight: FontWeight.w700, fontSize: 14),
                ),
              ],
            ),
          ),
          ValueListenableBuilder<int>(
            valueListenable: _tick,
            builder: (_, __, ___) {
              final endsIn = (d['ends_in'] as num?)?.toInt() ?? 0;
              final left = endsIn - DateTime.now().difference(_fetchedAt).inSeconds;
              return Text(_in(left), style: TextStyle(color: fg.withOpacity(.55), fontSize: 12));
            },
          ),
        ],
      ),
    );
  }

  Widget _upcomingRow(Map<String, dynamic> u, Color accent, Color fg) {
    final live = u['is_live'] == true;
    final block = (u['block'] ?? '').toString();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          SizedBox(
            width: 48,
            child: Text(_hm(u['start'] as num), style: TextStyle(color: fg.withOpacity(.55), fontWeight: FontWeight.w700, fontSize: 13)),
          ),
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(shape: BoxShape.circle, color: live ? Colors.redAccent : accent.withOpacity(.6)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              (u['title'] ?? '').toString(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: fg, fontWeight: live ? FontWeight.w800 : FontWeight.w600, fontSize: 14),
            ),
          ),
          if (live)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(color: Colors.redAccent, borderRadius: BorderRadius.circular(6)),
              child: const Text('DIRECT', style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w800)),
            )
          else if (block.isNotEmpty)
            Text(block, style: TextStyle(color: fg.withOpacity(.4), fontSize: 11)),
        ],
      ),
    );
  }

  void _openSchedule(BuildContext context, Color accent, Color fg) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: isDark ? const Color(0xFF14101A) : Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(22))),
      builder: (_) => _ScheduleSheet(accent: accent, fg: fg),
    );
  }
}

// ─────────────────────────── Programme de la journée ───────────────────────────

class _ScheduleSheet extends StatefulWidget {
  final Color accent;
  final Color fg;
  const _ScheduleSheet({required this.accent, required this.fg});

  @override
  State<_ScheduleSheet> createState() => _ScheduleSheetState();
}

class _ScheduleSheetState extends State<_ScheduleSheet> {
  DateTime _day = DateTime.now();
  List<Map<String, dynamic>> _segs = [];
  bool _loading = true;
  bool _error = false;
  int _nowTs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  String _ymd(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  String _hm(num ts) {
    final d = DateTime.fromMillisecondsSinceEpoch(ts.toInt() * 1000);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  String _label() {
    const days = ['lundi', 'mardi', 'mercredi', 'jeudi', 'vendredi', 'samedi', 'dimanche'];
    final today = DateTime.now();
    final same = _day.year == today.year && _day.month == today.month && _day.day == today.day;
    return same ? 'Aujourd\'hui' : '${days[_day.weekday - 1]} ${_day.day}/${_day.month}';
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = false;
    });
    try {
      final res = await RequestService().get('/blowmusic/tv/schedule', queryParameters: {'date': _ymd(_day)});
      final data = res.data?['data'];
      final list = (data?['segments'] as List<dynamic>? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      if (!mounted) return;
      setState(() {
        _segs = list;
        _nowTs = (data?['now'] as num?)?.toInt() ?? _nowTs;
        _loading = false;
      });
      final idx = list.indexWhere((s) => (s['start'] as num) <= _nowTs && (s['end'] as num) > _nowTs);
      if (idx > 3) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) {
            _scroll.jumpTo((idx * 52.0).clamp(0.0, _scroll.position.maxScrollExtent).toDouble());
          }
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = true;
      });
    }
  }

  void _shift(int days) {
    _day = _day.add(Duration(days: days));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final fg = widget.fg;
    final accent = widget.accent;
    return SizedBox(
      height: MediaQuery.of(context).size.height * .8,
      child: Column(
        children: [
          const SizedBox(height: 10),
          Container(width: 40, height: 4, decoration: BoxDecoration(color: fg.withOpacity(.2), borderRadius: BorderRadius.circular(2))),
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
            child: Row(
              children: [
                IconButton(onPressed: () => _shift(-1), icon: Icon(Icons.chevron_left_rounded, color: fg)),
                Expanded(
                  child: Text(
                    _label(),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: fg, fontSize: 17, fontWeight: FontWeight.w800),
                  ),
                ),
                IconButton(onPressed: () => _shift(1), icon: Icon(Icons.chevron_right_rounded, color: fg)),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error
                    ? Center(child: Text('Programme indisponible.', style: TextStyle(color: fg.withOpacity(.6))))
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                        itemCount: _segs.length,
                        itemBuilder: (_, i) {
                          final s = _segs[i];
                          final live = s['is_live'] == true;
                          final isNow = (s['start'] as num) <= _nowTs && (s['end'] as num) > _nowTs;
                          return Container(
                            height: 52,
                            margin: const EdgeInsets.only(bottom: 0),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: isNow ? accent.withOpacity(.12) : Colors.transparent,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Row(
                              children: [
                                SizedBox(
                                  width: 48,
                                  child: Text(_hm(s['start'] as num), style: TextStyle(color: fg.withOpacity(.6), fontWeight: FontWeight.w700, fontSize: 13)),
                                ),
                                Container(
                                  width: 8,
                                  height: 8,
                                  decoration: BoxDecoration(shape: BoxShape.circle, color: live ? Colors.redAccent : accent.withOpacity(.55)),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    (s['title'] ?? '').toString(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(color: fg, fontWeight: isNow || live ? FontWeight.w800 : FontWeight.w600, fontSize: 14),
                                  ),
                                ),
                                if (isNow)
                                  Text('EN CE MOMENT', style: TextStyle(color: accent, fontSize: 10, fontWeight: FontWeight.w800))
                                else if (live)
                                  const Text('DIRECT', style: TextStyle(color: Colors.redAccent, fontSize: 10, fontWeight: FontWeight.w800)),
                              ],
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}


/// Carte « Blow TV en ce moment » pour l'onglet Accueil : montre ce qui passe sur la chaîne 24h/24
/// et ouvre l'onglet Direct d'un appui. Invisible si la chaîne est désactivée ou vide.
class BmTvHomeCard extends StatefulWidget {
  final Color accent;
  final Color fg;
  const BmTvHomeCard({super.key, required this.accent, required this.fg});

  @override
  State<BmTvHomeCard> createState() => _BmTvHomeCardState();
}

class _BmTvHomeCardState extends State<BmTvHomeCard> {
  Map<String, dynamic>? _d;
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _load();
    _t = Timer.periodic(const Duration(seconds: 60), (_) => _load());
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final res = await RequestService().get('/blowmusic/tv/now');
      final raw = res.data?['data'];
      if (!mounted) return;
      setState(() => _d = raw is Map ? Map<String, dynamic>.from(raw) : null);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final d = _d;
    if (d == null || d['enabled'] != true) return const SizedBox.shrink();
    final item = d['item'] is Map ? Map<String, dynamic>.from(d['item'] as Map) : null;
    final liveWin = d['live_window'] is Map ? Map<String, dynamic>.from(d['live_window'] as Map) : null;
    if (item == null && liveWin == null) return const SizedBox.shrink();

    final accent = widget.accent;
    final title = liveWin != null ? (liveWin['title'] ?? 'Direct').toString() : (item!['title'] ?? '').toString();
    final thumb = item?['thumbnail']?.toString();
    final channel = (d['title'] ?? 'Blow TV').toString();

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () => Get.find<BlowMusicController>().changeTab(1),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: LinearGradient(colors: [accent.withOpacity(.95), Color.lerp(accent, const Color(0xFF7C3AED), .6)!]),
          ),
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: 96,
                  height: 54,
                  child: (thumb != null && thumb.isNotEmpty)
                      ? Image.network(thumb, fit: BoxFit.cover, errorBuilder: (_, __, ___) => _ph())
                      : _ph(),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${channel.toUpperCase()}  ·  ${liveWin != null ? 'EN DIRECT' : 'EN CONTINU'}',
                      style: const TextStyle(color: Colors.white70, fontSize: 10.5, fontWeight: FontWeight.w800, letterSpacing: .6),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 14.5, fontWeight: FontWeight.w800),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.play_circle_fill_rounded, color: Colors.white, size: 34),
            ],
          ),
        ),
      ),
    );
  }

  Widget _ph() => Container(
        color: Colors.black26,
        child: const Icon(Icons.live_tv_rounded, color: Colors.white70),
      );
}

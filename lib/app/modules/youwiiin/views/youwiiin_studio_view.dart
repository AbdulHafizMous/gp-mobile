// lib/app/modules/youwiiin/views/youwiiin_studio_view.dart
//
// Fiche studio : « Un jeu VRyKO Studio ». Youwiiin n'est que l'hébergeur ; le studio est l'éditeur.
// Données : GET /gamez/studios/{id} (config/studios.php côté Laravel) + jeux du catalogue déjà chargé.

import 'package:flutter/material.dart';
import 'package:get/get.dart';
import '../controllers/youwiiin_controller.dart';
import '../widgets/youwiiin_style.dart';
import 'youwiiin_home_view.dart' show playGame;

class YouwiiinStudioView extends StatefulWidget {
  final String studioId;
  final String? fallbackName;
  const YouwiiinStudioView({super.key, required this.studioId, this.fallbackName});

  @override
  State<YouwiiinStudioView> createState() => _YouwiiinStudioViewState();
}

class _YouwiiinStudioViewState extends State<YouwiiinStudioView> {
  Map<String, dynamic>? p;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    gzController.studioProfile(widget.studioId).then((v) {
      if (mounted) setState(() { p = v; loading = false; });
    });
  }

  @override
  Widget build(BuildContext context) {
    final st = YwStyle.of(context);
    final name = (p?['name'] ?? widget.fallbackName ?? 'Studio').toString();
    final labels = (p?['labels'] is List) ? (p!['labels'] as List).map((e) => e.toString()).toList() : <String>[];
    final games = gzController.catalog.where((g) => g.studioId == widget.studioId).toList();
    return Scaffold(
      backgroundColor: st.bg,
      appBar: AppBar(backgroundColor: st.bg, elevation: 0, foregroundColor: st.fg, title: Text(name, style: const TextStyle(fontWeight: FontWeight.w800))),
      body: loading && p == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 32), children: [
              Text(name, style: TextStyle(color: st.fg, fontSize: 30, fontWeight: FontWeight.w900, height: 1.1)),
              if (p?['signature'] != null) ...[
                const SizedBox(height: 6),
                Text(p!['signature'].toString(), style: TextStyle(color: st.sub, fontSize: 15, fontStyle: FontStyle.italic)),
              ],
              if (p?['tagline'] != null) ...[
                const SizedBox(height: 4),
                Text(p!['tagline'].toString(), style: TextStyle(color: st.sub, fontSize: 13)),
              ],
              const SizedBox(height: 18),
              if (p?['description'] != null) Text(p!['description'].toString(), style: TextStyle(color: st.fg, fontSize: 15, height: 1.45)),
              if (labels.isNotEmpty) ...[
                const SizedBox(height: 16),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final l in labels)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(color: st.faint, borderRadius: BorderRadius.circular(20)),
                      child: Text(l, style: TextStyle(color: st.fg, fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                ]),
              ],
              const SizedBox(height: 26),
              Text('Jeux du studio', style: TextStyle(color: st.fg, fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 10),
              if (games.isEmpty) Text('Bientôt de nouveaux jeux.', style: TextStyle(color: st.sub)),
              for (final g in games)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  onTap: () => playGame(g),
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: SizedBox(
                      width: 52, height: 52,
                      child: g.iconUrl != null
                          ? Image.network(g.iconUrl!, fit: BoxFit.cover, errorBuilder: (_, __, ___) => Container(color: g.accent))
                          : Container(color: g.accent),
                    ),
                  ),
                  title: Text(g.name, style: TextStyle(color: st.fg, fontWeight: FontWeight.w700)),
                  subtitle: Text(g.description ?? '', maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: st.sub, fontSize: 12.5)),
                  trailing: Icon(Icons.play_arrow_rounded, color: st.fg),
                ),
            ]),
    );
  }
}

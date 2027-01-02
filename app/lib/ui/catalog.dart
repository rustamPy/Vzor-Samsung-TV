import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'dart:async';

import 'package:flutter/material.dart';

import '../core/premium.dart';
import '../core/site.dart';
import '../core/search.dart';
import 'ai_screen.dart';
import 'evening_screen.dart';
import 'theme.dart';
import 'tv_keys.dart';
import 'widgets.dart';

class CatalogList extends StatelessWidget {
  const CatalogList({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: ActionChip(
                avatar: const Icon(CupertinoIcons.sparkles, size: 16),
                label: const Text('Что посмотреть'),
                onPressed: () => openEvening(context),
              ),
            ),
          ),
          for (final g in SiteClient.provider.groups) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
              child: Text(g.$1, style: K.shelf),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(spacing: 8, runSpacing: 8, children: [
                for (final c in g.$2)
                  ActionChip(
                    label: Text(c.name),
                    onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => SectionScreen(title: c.name, path: c.path),
                    )),
                  ),
              ]),
            ),
          ],
        ],
    );
  }
}

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, this.initial = ''});
  final String initial;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  late final controller = TextEditingController(text: widget.initial);
  late String query = widget.initial.trim().length >= 2 ? widget.initial.trim() : '';
  SearchKind kind = SearchKind.all;
  Timer? debounce;

  void _changed(String v) {
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 600), () {
      if (v.trim().length >= 2 && v.trim() != query) setState(() => query = v.trim());
    });
  }

  @override
  void dispose() {
    debounce?.cancel();
    controller.dispose();
    super.dispose();
  }

  /// The TV's own keys: into the same field, searched for the same way.
  void _keys(String text) {
    controller.value = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    if (text.trim().isEmpty) {
      debounce?.cancel();
      setState(() => query = '');
    } else {
      _changed(text);
    }
  }

  void _askAi() => Navigator.of(context).push(MaterialPageRoute(builder: (_) => AiScreen(text: controller.text.trim())));

  Widget _field({required Widget? suffix}) => TextField(
        controller: controller,
        autofocus: false,
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: 'Фильм, сериал, аниме…',
          hintStyle: K.card.copyWith(fontSize: 22, height: 1.2, color: K.faint),
          prefixIcon: const Icon(CupertinoIcons.search, size: 20, color: K.amber),
          prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 44),
          contentPadding: const EdgeInsets.symmetric(vertical: 9),
          isDense: true,
          // A line of light under the words, as in Kinolet.
          enabledBorder: const UnderlineInputBorder(borderSide: BorderSide(color: K.amber, width: 2)),
          focusedBorder: const UnderlineInputBorder(borderSide: BorderSide(color: K.amber, width: 2)),
          suffixIconConstraints: const BoxConstraints(minHeight: 40),
          suffixIcon: suffix,
        ),
        style: K.card.copyWith(fontSize: 22, height: 1.2),
        onChanged: _changed,
        onSubmitted: (v) => setState(() => query = v.trim()),
      );

  Widget _results() => Column(children: [
        _kinds(),
        Expanded(
          child: query.isEmpty
              ? const CatalogList()
              : _SmartResults(key: ValueKey('$query|${kind.name}'), query: query, kind: kind),
        ),
      ]);

  @override
  Widget build(BuildContext context) {
    if (Orientation2.tv) {
      return Scaffold(
        resizeToAvoidBottomInset: false, // the field is at the top: the keyboard takes nothing of it
        body: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: 310,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(K.pad, 32, 0, 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                _field(suffix: null),
                const SizedBox(height: 18),
                Expanded(
                  child: TvKeys(
                    onType: (c) => _keys(controller.text + c),
                    onDelete: () => _keys(controller.text.characters.skipLast(1).toString()),
                    onClear: () => _keys(''),
                  ),
                ),
                const SizedBox(height: 8),
                TextButton.icon(onPressed: _askAi, icon: const Icon(CupertinoIcons.sparkles, size: 18), label: const Text('Спросить ИИ')),
              ]),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(child: Padding(padding: const EdgeInsets.only(top: 32), child: _results())),
        ]),
      );
    }
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 64,
        title: _field(
          suffix: Row(mainAxisSize: MainAxisSize.min, children: [
            if (query.isNotEmpty)
              IconButton(icon: const Icon(CupertinoIcons.xmark_circle_fill, size: 18), onPressed: () { controller.clear(); setState(() => query = ''); }),
            TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(0, 36), padding: const EdgeInsets.symmetric(horizontal: 12)),
              onPressed: _askAi,
              child: Text(MediaQuery.sizeOf(context).width < 600 ? 'ИИ' : 'Спросить ИИ'),
            ),
          ]),
        ),
      ),
      body: _results(),
    );
  }

  /// Film, series, cartoon or anime; a kind typed into the query ("аниме наруто") shows here too.
  Widget _kinds() {
    final typed = SearchKind.fromQuery(query).$1;
    final shown = typed ?? kind;
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
        children: [
          if (Premium.here) const Padding(padding: EdgeInsets.symmetric(horizontal: 4), child: PremiumChip()),
          for (final k in SearchKind.values)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: ChoiceChip(
                label: Text(k.title),
                selected: k == shown,
                onSelected: (_) {
                  if (typed != null && k != typed) {
                    // The kind word in the field would win: take it out.
                    final rest = SearchKind.fromQuery(query).$2;
                    controller.text = rest;
                    query = rest;
                  }
                  setState(() => kind = k);
                },
              ),
            ),
        ],
      ),
    );
  }
}


/// Search results; when the typed query found nothing and a fixed one did, says what was searched.
class _SmartResults extends StatefulWidget {
  const _SmartResults({super.key, required this.query, required this.kind});
  final String query;
  final SearchKind kind;

  @override
  State<_SmartResults> createState() => _SmartResultsState();
}

class _SmartResultsState extends State<_SmartResults> {
  late final search = SmartSearch(widget.query, kind: widget.kind);

  @override
  Widget build(BuildContext context) {
    return PagedGrid(
      load: search.load,
      header: ValueListenableBuilder<String?>(
        valueListenable: search.corrected,
        builder: (_, fixed, _) => fixed == null
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text('Ничего не нашлось по «${widget.query}», показываю «$fixed»',
                    style: const TextStyle(color: AppColors.secondary, fontSize: 13)),
              ),
      ),
    );
  }
}

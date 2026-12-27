import 'package:flutter/material.dart';
import 'package:open_tv/models/id_data.dart';

class SelectDialog extends StatefulWidget {
  const SelectDialog(
      {super.key,
      required this.action,
      required this.data,
      required this.title,
      this.selected});
  final Function(int id) action;
  final List<IdData<String>> data;
  final String title;

  /// What is in force now: ticked, and where the remote starts from.
  final int? selected;

  @override
  State<SelectDialog> createState() => _SelectDialogState();
}

class _SelectDialogState extends State<SelectDialog> {
  final _current = GlobalKey();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = _current.currentContext;
      if (row != null) Scrollable.ensureVisible(row, alignment: 0.5);
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SingleChildScrollView(
          child: Column(
        mainAxisSize: MainAxisSize.min,
        children: widget.data.map(getItem).toList(),
      )),
    );
  }

  Widget getItem(IdData<String> item) {
    final current = item.id == widget.selected;
    return ListTile(
      key: current ? _current : null,
      title: Text(item.data),
      autofocus: current,
      trailing: current ? const Icon(Icons.check) : null,
      onTap: () => widget.action(item.id),
    );
  }
}

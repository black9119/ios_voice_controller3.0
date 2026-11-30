import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'app_fonts.dart';
import 'globals.dart';
import 'pressable.dart';

/// 最近通话（对齐 iOS 12 原生 Phone「最近通话」界面）
class RecordsScreen extends StatelessWidget {
  const RecordsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(child: const RecentCallsView()),
    );
  }
}

class RecentCallsView extends StatefulWidget {
  const RecentCallsView({super.key});

  @override
  State<RecentCallsView> createState() => _RecentCallsViewState();
}

class _RecentCallsViewState extends State<RecentCallsView> {
  static const Color _blue = Color(0xFF0A84FF);
  static const Color _grey = Color(0xFF8E8E93);
  static const Color _red = Color(0xFFFF3B30);
  static const Color _separator = Color(0xFF38383A);
  static const Color _field = Color(0xFF1C1C1E);
  static const Color _badgeBg = Color(0xFF2C2C2E);
  static const Color _avatarBg = Color(0xFF3A3A3C);

  List<CallRecord> _records = <CallRecord>[];
  int _filter = 0; // 0 所有通话 / 1 未接来电
  String _keyword = '';
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final List<CallRecord> list = await Globals.loadRecords();
    if (!mounted) return;
    setState(() => _records = list);
  }

  List<CallRecord> get _visible {
    return _records.where((CallRecord r) {
      if (_filter == 1 && r.answered) return false;
      if (_keyword.isNotEmpty && !r.number.contains(_keyword)) return false;
      return true;
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const SizedBox(height: 8),
        // 顶栏：编辑 + 居中胶囊分段控件
        SizedBox(
          height: 34,
          child: Stack(
            children: <Widget>[
              Positioned(
                left: 20,
                top: 0,
                bottom: 0,
                child: Pressable(
                  haptic: false,
                  onTap: () {},
                  child: const Center(
                    child: Text(
                      '编辑',
                      style: TextStyle(
                        color: _blue,
                        fontSize: 16,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ),
                ),
              ),
              Center(child: _buildSegmented()),
            ],
          ),
        ),
        const SizedBox(height: 14),
        const Padding(
          padding: EdgeInsets.only(left: 20, right: 20),
          child: Text(
            '最近通话',
            style: TextStyle(
              color: Colors.white,
              fontFamily: AppFonts.displayFamily,
              fontSize: 34,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
              height: 1.1,
            ),
          ),
        ),
        const SizedBox(height: 18),
        _buildSearchBar(),
        const SizedBox(height: 8),
        Expanded(
          child: _visible.isEmpty
              ? const Center(
                  child: Text(
                    '暂无通话记录',
                    style: TextStyle(color: _grey, fontSize: 15),
                  ),
                )
              : ListView.builder(
                  padding: EdgeInsets.zero,
                  itemCount: _visible.length,
                  itemBuilder: (BuildContext context, int index) {
                    return _buildRow(_visible[index], index == _visible.length - 1);
                  },
                ),
        ),
      ],
    );
  }

  // ================= 顶部胶囊分段控件 =================
  Widget _buildSegmented() {
    return Container(
      height: 32,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: _field,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _segItem('所有通话', 0),
          _segItem('未接来电', 1),
        ],
      ),
    );
  }

  Widget _segItem(String text, int value) {
    final bool active = _filter == value;
    return Pressable(
      onTap: () => setState(() => _filter = value),
      pressedScale: 0.95,
      child: Container(
        height: 28,
        padding: EdgeInsets.symmetric(horizontal: active ? 14 : 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? const Color(0xFFF2F2F7) : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Text(
          text,
          style: TextStyle(
            color: active ? Colors.black : Colors.white,
            fontSize: 13,
            fontWeight: active ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }

  // ================= 搜索框 =================
  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: _field,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: <Widget>[
            const Icon(CupertinoIcons.search, color: _grey, size: 18),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                controller: _searchController,
                onChanged: (String v) => setState(() => _keyword = v),
                style: const TextStyle(color: Colors.white, fontSize: 16),
                cursorColor: _blue,
                decoration: const InputDecoration(
                  isDense: true,
                  contentPadding: EdgeInsets.zero,
                  border: InputBorder.none,
                  hintText: '搜索',
                  hintStyle: TextStyle(color: _grey, fontSize: 16),
                ),
              ),
            ),
            const Icon(CupertinoIcons.mic, color: _grey, size: 18),
            const SizedBox(width: 4),
          ],
        ),
      ),
    );
  }

  // ================= 单条记录 =================
  Widget _buildRow(CallRecord record, bool isLast) {
    final bool missed = !record.answered;
    final String subline = missed
        ? '未接通'
        : (record.direction == 'in'
            ? '电话 · ${Globals.formatDuration(record.duration)}'
            : '电话 · ${Globals.formatDuration(record.duration)}');

    return Container(
      height: 56,
      child: Column(
        children: <Widget>[
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(left: 20, right: 16),
              child: Row(
                children: <Widget>[
                  // 头像
                  Container(
                    width: 40,
                    height: 40,
                    decoration: const BoxDecoration(
                      color: _avatarBg,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      CupertinoIcons.person_fill,
                      color: Color(0xFF8E8E93),
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 12),
                  // 姓名 / 号码 + 副行
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          record.number,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: missed ? _red : Colors.white,
                            fontSize: 19,
                            fontWeight: FontWeight.w600,
                            height: 1.15,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: <Widget>[
                            if (missed) ...<Widget>[
                              Icon(
                                record.direction == 'in'
                                    ? CupertinoIcons.arrow_down_left
                                    : CupertinoIcons.arrow_up_right,
                                color: _grey,
                                size: 11,
                              ),
                              const SizedBox(width: 3),
                            ],
                            _buildSimBadge(),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                subline,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: _grey,
                                  fontSize: 13,
                                  height: 1.1,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 时间
                  Text(
                    Globals.formatRecordTime(record.time),
                    style: const TextStyle(
                      color: _grey,
                      fontSize: 15,
                      height: 1.1,
                    ),
                  ),
                  const SizedBox(width: 12),
                  // 详情按钮
                  const Icon(CupertinoIcons.info_circle, color: _blue, size: 22),
                ],
              ),
            ),
          ),
          // 分隔线（左侧缩进，与原生一致）
          if (!isLast)
            Padding(
              padding: const EdgeInsets.only(left: 72),
              child: Container(height: 0.5, color: _separator),
            ),
        ],
      ),
    );
  }

  /// 「副号 / 主号」小标签
  Widget _buildSimBadge() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: _badgeBg,
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        Globals.currentPort,
        style: const TextStyle(
          color: Color(0xFFE5E5EA),
          fontSize: 10,
          fontWeight: FontWeight.w500,
          height: 1.1,
        ),
      ),
    );
  }
}

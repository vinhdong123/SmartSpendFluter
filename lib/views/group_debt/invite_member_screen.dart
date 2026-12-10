import 'package:material_ui/material_ui.dart';
import '../../core/constants/app_colors.dart';
import '../../controllers/group_debt_controller.dart';
import '../../models/group_models.dart';
import '../widgets/common_widgets.dart';
import '../widgets/ui_kit.dart';

class InviteMemberScreen extends StatefulWidget {
  final String groupId;
  const InviteMemberScreen({super.key, required this.groupId});

  @override
  State<InviteMemberScreen> createState() => _InviteMemberScreenState();
}

class _InviteMemberScreenState extends State<InviteMemberScreen> {
  final GroupDebtController _controller = GroupDebtController();
  final _input = TextEditingController();
  GroupDetail? _group;
  bool _sending = false;
  bool _byEmail = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final g = await _controller.fetchGroup(widget.groupId);
    if (mounted) setState(() => _group = g);
  }

  Future<void> _invite() async {
    if (_sending) return;
    final text = _input.text.trim();
    if (text.isEmpty) {
      showSnack(context, _byEmail ? 'Nhập email người cần mời' : 'Nhập tên thành viên', isError: true);
      return;
    }
    if (_byEmail && !_controller.canShareGroups) {
      showSnack(context, 'Đăng nhập Firebase để mời bằng email.', isError: true);
      return;
    }
    setState(() => _sending = true);
    try {
      String message;
      if (_byEmail) {
        final name = await _controller.addMemberByEmail(widget.groupId, text);
        message = 'Đã thêm $name vào nhóm';
      } else {
        await _controller.addMember(widget.groupId, text);
        message = 'Đã thêm $text vào nhóm';
      }
      if (!mounted) return;
      _input.clear();
      await _load();
      if (mounted) showSnack(context, message);
    } catch (e) {
      if (mounted) showSnack(context, e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final g = _group;
    return SubPage(
      title: 'Thêm thành viên',
      bottom: BottomPrimary(
        text: _byEmail ? 'Gửi lời mời' : 'Thêm vào nhóm',
        onPressed: _invite,
        loading: _sending,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SegmentedTabs(
            labels: const ['Nhập tên', 'Mời qua email'],
            selected: _byEmail ? 1 : 0,
            onChanged: (index) {
              if (_sending) return;
              _input.clear();
              setState(() => _byEmail = index == 1);
            },
          ),
          LabeledInput(
            label: _byEmail ? 'Email thành viên' : 'Tên thành viên',
            controller: _input,
            icon: Icons.person_add_alt_outlined,
            hint: _byEmail ? 'minh@email.com' : 'Ví dụ: Minh',
            keyboardType: _byEmail ? TextInputType.emailAddress : TextInputType.name,
            capitalization: _byEmail ? TextCapitalization.none : TextCapitalization.words,
          ),
          const SectionLabel('Thành viên hiện tại'),
          if (g == null)
            const Center(child: CircularProgressIndicator(color: AppColors.primary))
          else
            ListCard(
              children: [
                for (var i = 0; i < g.members.length; i++)
                  ListRow(
                    leading: const IconBadge(icon: Icons.person_outline_rounded, size: 48),
                    title: g.members[i].isMe ? '${g.members[i].name == 'Bạn' ? 'Bạn' : g.members[i].name} (bạn)' : g.members[i].name,
                    subtitle: g.members[i].isMe ? 'Chủ nhóm' : 'Đã tham gia',
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

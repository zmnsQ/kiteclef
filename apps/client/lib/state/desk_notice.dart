enum NoticeKind { info, success, warning, error, access, file }

class DeskNotice {
  const DeskNotice(this.text, {this.kind = NoticeKind.info, this.sessionId});
  final String text;
  final NoticeKind kind;
  final String? sessionId;
}

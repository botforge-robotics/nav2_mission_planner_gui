import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nav2_mission_planner/widgets/connection_link_switch.dart';

void main() {
  group('ConnectionLinkSwitch.parseAvailableLinks', () {
    test('returns bothAvailable true only when both Wi-Fi and Ethernet have distinct IPs', () {
      final both = ConnectionLinkSwitch.parseAvailableLinks({
        'wifi_connected': true,
        'wifi_ip': '192.168.0.127',
        'ethernet_connected': true,
        'ethernet_ip': '10.42.1.1',
      });
      expect(both.bothAvailable, isTrue);
      expect(both.wifiIp, '192.168.0.127');
      expect(both.ethernetIp, '10.42.1.1');

      final wifiOnly = ConnectionLinkSwitch.parseAvailableLinks({
        'wifi_connected': true,
        'wifi_ip': '192.168.0.127',
        'ethernet_connected': false,
        'ethernet_ip': '',
      });
      expect(wifiOnly.bothAvailable, isFalse);

      final ethOnly = ConnectionLinkSwitch.parseAvailableLinks({
        'wifi_connected': false,
        'wifi_ip': '',
        'ethernet_connected': true,
        'ethernet_ip': '10.42.1.1',
      });
      expect(ethOnly.bothAvailable, isFalse);
    });
  });

  testWidgets('SegmentedButton renders Wired and Wireless options cleanly', (tester) async {
    bool wired = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SegmentedButton<bool>(
              segments: const [
                ButtonSegment<bool>(value: true, label: Text('Wired (10.42.1.1)')),
                ButtonSegment<bool>(value: false, label: Text('Wireless (192.168.0.127)')),
              ],
              selected: {wired},
              onSelectionChanged: (s) => setState(() => wired = s.first),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Wired (10.42.1.1)'), findsOneWidget);
    expect(find.text('Wireless (192.168.0.127)'), findsOneWidget);
    await tester.tap(find.text('Wireless (192.168.0.127)'));
    await tester.pump();
    expect(wired, isFalse);
  });
}

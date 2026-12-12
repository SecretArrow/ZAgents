import 'package:flutter_test/flutter_test.dart';
import 'package:zagents/services/opencode_approval.dart';
import 'package:zagents/services/opencode_task_model.dart';

void main() {
  group('detectOpenCodeApprovalRequest', () {
    test('parses the action and consequences around the first pipe', () {
      final OpenCodeApprovalRequest? request = detectOpenCodeApprovalRequest(
        'ZAGENTS-APPROVAL: send the invoice email | customer is billed',
      );

      expect(request, isNotNull);
      expect(request!.action, 'send the invoice email');
      expect(request!.consequences, 'customer is billed');
    });

    test('trims segments and keeps the first marker line found', () {
      final OpenCodeApprovalRequest? request = detectOpenCodeApprovalRequest(
        'Planning the deploy.\n'
        'ZAGENTS-APPROVAL:  push to prod  |  users see it  \n'
        'ZAGENTS-APPROVAL: revert | nothing happens',
      );

      expect(request, isNotNull);
      expect(request!.action, 'push to prod');
      expect(request!.consequences, 'users see it');
    });

    test('a marker line without a pipe degrades to null', () {
      expect(detectOpenCodeApprovalRequest('ZAGENTS-APPROVAL: nope'), isNull);
    });

    test('empty action or empty consequences degrade to null', () {
      final OpenCodeApprovalRequest? noAction = detectOpenCodeApprovalRequest(
        'ZAGENTS-APPROVAL:  | billed',
      );
      final OpenCodeApprovalRequest? noCost = detectOpenCodeApprovalRequest(
        'ZAGENTS-APPROVAL: act |  ',
      );

      expect(noAction, isNull);
      expect(noCost, isNull);
    });

    test('no marker, or a lowercase one, yields null', () {
      final OpenCodeApprovalRequest? absent = detectOpenCodeApprovalRequest(
        'All done, no markers in this reply.',
      );
      final OpenCodeApprovalRequest? lower = detectOpenCodeApprovalRequest(
        'zagents-approval: act | consequences',
      );

      expect(absent, isNull);
      expect(lower, isNull);
    });
  });

  group('detectOpenCodeCompletion', () {
    test('reads the payload after the marker, trimmed', () {
      final String? summary = detectOpenCodeCompletion(
        'ZAGENTS-COMPLETE: build verified, tests pass ',
      );

      expect(summary, 'build verified, tests pass');
    });

    test('finds the marker mid-text and as the final line', () {
      final String? mid = detectOpenCodeCompletion(
        'Working on the objective now.\n'
        'ZAGENTS-COMPLETE: build green\n'
        'Thanks for the run, closing out.',
      );
      final String? last = detectOpenCodeCompletion(
        'step 1: scaffold done\n'
        'step 2: tests written\n'
        'ZAGENTS-COMPLETE: all steps verified',
      );

      expect(mid, 'build green');
      expect(last, 'all steps verified');
    });

    test('absent marker or empty payload after trim yield null', () {
      expect(detectOpenCodeCompletion('Nothing to see.'), isNull);
      expect(detectOpenCodeCompletion('ZAGENTS-COMPLETE:   '), isNull);
    });

    test('first occurrence wins; lowercase is not the protocol', () {
      final String? first = detectOpenCodeCompletion(
        'ZAGENTS-COMPLETE: first summary of the run\n'
        'ZAGENTS-COMPLETE: second summary ignored',
      );

      expect(first, 'first summary of the run');
      expect(detectOpenCodeCompletion('zagents-complete: nope'), isNull);
    });
  });

  group('detectOpenCodeBlocked', () {
    test('reads the blocker payload after the marker, trimmed', () {
      final String? blocker = detectOpenCodeBlocked(
        'ZAGENTS-BLOCKED:  the API key is missing  ',
      );

      expect(blocker, 'the API key is missing');
    });

    test('absent, empty or lowercase markers yield null', () {
      expect(detectOpenCodeBlocked('No blocker at all.'), isNull);
      expect(detectOpenCodeBlocked('ZAGENTS-BLOCKED:'), isNull);
      expect(detectOpenCodeBlocked('zagents-blocked: nope'), isNull);
    });
  });

  group('detectOpenCodeArtifacts', () {
    test('splits on commas, trims tokens and drops empty ones', () {
      final List<String> paths = detectOpenCodeArtifacts(
        'ZAGENTS-ARTIFACTS: lib/a.dart , , lib/b.dart,  ,',
      );

      expect(paths, <String>['lib/a.dart', 'lib/b.dart']);
    });

    test('merges every marker line, de-duplicated, order kept', () {
      final List<String> paths = detectOpenCodeArtifacts(
        'ZAGENTS-ARTIFACTS: lib/a.dart, lib/b.dart\n'
        'still working\n'
        'ZAGENTS-ARTIFACTS: lib/b.dart, lib/c.dart',
      );

      expect(paths, <String>['lib/a.dart', 'lib/b.dart', 'lib/c.dart']);
    });

    test('an empty marker line contributes nothing', () {
      final List<String> paths = detectOpenCodeArtifacts(
        'ZAGENTS-ARTIFACTS:\nsome prose\nZAGENTS-ARTIFACTS: lib/a.dart',
      );

      expect(paths, <String>['lib/a.dart']);
    });

    test('no marker, or a lowercase one, yields the empty list', () {
      expect(detectOpenCodeArtifacts('No files touched.'), isEmpty);
      expect(detectOpenCodeArtifacts('zagents-artifacts: lib/x'), isEmpty);
    });
  });

  group('marker constants', () {
    test('the four wire markers are the exact protocol strings', () {
      expect(kOpenCodeApprovalMarker, 'ZAGENTS-APPROVAL:');
      expect(kOpenCodeCompleteMarker, 'ZAGENTS-COMPLETE:');
      expect(kOpenCodeBlockedMarker, 'ZAGENTS-BLOCKED:');
      expect(kOpenCodeArtifactsMarker, 'ZAGENTS-ARTIFACTS:');
    });
  });

  group('kOpenCodeApprovalCategories', () {
    test('lists the consequential actions from the feature spec', () {
      const List<String> categories = kOpenCodeApprovalCategories;

      expect(categories, hasLength(9));
      expect(categories.toSet(), hasLength(categories.length));
      expect(categories, contains('sending email or external messages'));
      expect(categories, contains('financial transactions or fund transfers'));
      expect(categories, contains('destructive or irreversible operations'));
    });
  });

  group('openCodeTaskProtocolHeader', () {
    test('contains all four wire markers', () {
      final String header = openCodeTaskProtocolHeader();

      expect(header, contains(kOpenCodeApprovalMarker));
      expect(header, contains(kOpenCodeCompleteMarker));
      expect(header, contains(kOpenCodeBlockedMarker));
      expect(header, contains(kOpenCodeArtifactsMarker));
    });

    test('enumerates every approval category as a bullet', () {
      final String header = openCodeTaskProtocolHeader();

      for (final String category in kOpenCodeApprovalCategories) {
        expect(header, contains('  - $category\n'));
      }
    });

    test('is deterministic — two calls produce the same text', () {
      expect(openCodeTaskProtocolHeader(), openCodeTaskProtocolHeader());
    });

    test('stays compact and ends with a newline', () {
      final String header = openCodeTaskProtocolHeader();

      expect(header.endsWith('\n'), isTrue);
      expect(header.split('\n').length, lessThanOrEqualTo(30));
      expect(header, contains('ZAGENTS EXECUTION PROTOCOL'));
    });
  });
}

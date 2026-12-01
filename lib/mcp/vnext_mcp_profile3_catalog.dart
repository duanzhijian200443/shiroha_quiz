part of 'vnext_mcp_server.dart';

const _profile3Descriptions = <String, String>{
  'open_context': 'Open a Context under the current READ grant, or select '
      'authorized files. Use exactly one of these modes: '
      '(1) {} or {"scope":"authorized"} returns the aggregate contextRef '
      'for authorized banks and study queries. '
      '(2) {"targetRef":"..."} with optional "scope":"bank" returns a '
      'single-bank contextRef. Copy targetRef from list_question_banks. '
      '(3) {"contextRef":"..."} with optional pageSize/cursor lists authorized '
      'files for that bank, returning fileRef values and nextCursor. '
      '(4) {"contextRef":"...","fileRefs":["..."]} opens a separate File '
      'Context using fileRefs from mode 3 under the same parent contextRef. '
      'File modes require questionContent for the bank and fileContent for '
      'the authorized file scopes. Do not mix scope/targetRef with file '
      'parameters or paginate a Context-opening call.',
  'list_question_banks': 'List bank names and folders under an aggregate or '
      'single-bank contextRef from open_context. Requires READ. Use each '
      'returned targetRef with open_context to select that bank, not its name '
      'or folder path. Omit cursor for the first page, then pass nextCursor '
      'with the same contextRef until it is null. Counts are included only '
      'when studyStatistics is authorized.',
  'get_study_overview': 'Read question, mastery, due, today-practice, and '
      'wrong-question counts for an aggregate or single-bank contextRef from '
      'open_context. Requires READ and studyStatistics. Optional timezone is '
      'an IANA name. Omit it to use the App study timezone.',
  'get_due_review_summary': 'Read due-now and scheduled review counts and '
      'daily buckets for an aggregate or single-bank contextRef from '
      'open_context. Requires READ and studyStatistics. Pass offset-bearing '
      'RFC 3339 from/to instants for a half-open range [from, to) up to 90 days. '
      'Optional timezone is an IANA name. Omit it to use the App study timezone.',
  'get_weak_questions': 'Page weak-question previews and lapse metrics under '
      'an aggregate or single-bank contextRef from open_context. Requires READ, '
      'studyStatistics, and questionContent. Continue with nextCursor under '
      'the same Context. Use a returned questionRef with get_question_detail '
      'under the exact same contextRef, including an aggregate Context.',
  'search_questions': 'Search question previews under a single-bank contextRef '
      'from open_context. Requires READ and questionContent. Provide a non-empty '
      'query of at most 200 characters. Blank or whitespace-only queries are '
      'rejected. Omit cursor on the first page. Pass nextCursor with the same '
      'contextRef and query for each subsequent page until it is null. '
      'pageSize is 1–50 (default 20). Use a returned questionRef with '
      'get_question_detail under the same contextRef to read the full question.',
  'get_question_detail': 'Read a question’s structured stem, options, and any '
      'available answer and explanation. Requires READ and questionContent. '
      'Pass a questionRef returned by search_questions or get_weak_questions '
      'together with the exact parent contextRef used to obtain it.',
  'retrieve_file_content': 'Search verified extracted file content with a '
      'non-empty query and a File contextRef created by open_context with '
      'fileRefs. Requires READ, questionContent for the bank, and fileContent '
      'for the selected files. limit is 1–20 (default 8). Use returned '
      'passageRef values with get_file_passage under the same File Context.',
  'get_file_passage': 'Read verified passage chunks anchored at a passageRef '
      'from retrieve_file_content under the same File contextRef. Requires '
      'READ, questionContent for the bank, and fileContent for the selected '
      'files. Omit cursor at first. Pass nextCursor with the same contextRef '
      'and passageRef until it is null. '
      'Returns extracted content and location, without downloading the file '
      'or starting OCR.',
  'propose_generated_questions': 'Submit content-only Submission v1 to a '
      'single-bank contextRef opened from a targetRef. Requires current App '
      'STAGE authorization for that bank and foreground access on Android. '
      'The App’s saved policy chooses review or direct saving. Clients cannot '
      'set this mode. Use a new submissionKey for each new batch and '
      'retain it. Returns proposalId and the original submissionKey. '
      'STAGED acknowledges publication. formalCommit is NOT_REPORTED. '
      'If the response is lost or uncertain, call get_question_proposal '
      'with the original submissionKey before taking any further action. '
      'Do not replay an uncertain submission.',
  'get_question_proposal': 'Look up pending_review, committed, or rejected '
      'status and safe counts using the original submissionKey from '
      'propose_generated_questions. No contextRef is needed. Requires current '
      'READ and proposalMetadata consent for the same client profile and '
      'access to the original and current target scopes. Use it to check the '
      'outcome when a submission response was lost.',
};

JsonObject _profile3InputSchema(String tool, JsonObject admission) {
  final wire = admission.toJson();
  final fields = wire['properties'] as Map<String, dynamic>;
  switch (tool) {
    case 'open_context':
      wire['oneOf'] = [
        VnextMcpServer._object({
          'scope': {'const': 'authorized'}
        }),
        VnextMcpServer._object({
          'scope': {'const': 'bank'},
          'targetRef': fields['targetRef'],
        }, [
          'targetRef'
        ]),
        VnextMcpServer._object({
          for (final key in ['contextRef', 'pageSize', 'cursor'])
            key: fields[key],
        }, [
          'contextRef'
        ]),
        VnextMcpServer._object({
          'contextRef': fields['contextRef'],
          'fileRefs': fields['fileRefs'],
        }, [
          'contextRef',
          'fileRefs'
        ]),
      ];
      break;
    case 'search_questions':
      fields['query'] = {
        ...VnextMcpServer._query,
        'description': 'A non-empty search term, with at least one '
            'non-whitespace character. Reuse it when passing nextCursor.',
      };
      break;
    case 'propose_generated_questions':
      fields['submission'] = _submissionV1Schema;
      break;
    default:
      return admission;
  }
  return _DescribedProfile3Input(JsonObject.fromJson(wire), admission);
}

/// SDK 2.4.0 serializes Tool.inputSchema with toJson and validates calls with
/// toJsonValue. Keep its call envelope unchanged so the original Application
/// checks still own authorization, content rejection, and safe error codes.
final class _DescribedProfile3Input extends JsonObject {
  _DescribedProfile3Input(this._wire, this._admission);

  final JsonObject _wire, _admission;

  @override
  Map<String, dynamic> toJson() => _wire.toJson();

  @override
  Object toJsonValue() => _admission.toJsonValue();
}

const _submissionLocalKey = {
  'type': 'string',
  'pattern': GeneratedLimits.localKeyPattern,
};

Map<String, dynamic> _submissionObject(Map<String, dynamic> fields) =>
    VnextMcpServer._object(fields, fields.keys.toList());

Map<String, dynamic> _submissionArray(Map<String, dynamic> item,
        {int min = 0, required int max}) =>
    {'type': 'array', 'items': item, 'minItems': min, 'maxItems': max};

Map<String, dynamic> _submissionContent({bool nonempty = false}) =>
    _submissionArray({
      'oneOf': [
        for (final type in ['text', 'inline_math', 'block_math'])
          _submissionObject({
            'type': {'const': type},
            (type == 'text' ? 'text' : 'latex'): {'type': 'string'},
          }),
      ],
    }, min: nonempty ? 1 : 0, max: GeneratedLimits.contentNodeCount);

final _choiceAnswer = _submissionObject({
  'type': {'const': 'choice'},
  'optionKeys': _submissionArray(_submissionLocalKey, min: 1, max: 1),
});

final _contentAnswer = _submissionObject({
  'type': {'const': 'content'},
  'content': _submissionContent(nonempty: true),
});

final _submissionOption = _submissionObject({
  'optionKey': _submissionLocalKey,
  'label': {'type': 'string', 'minLength': 1},
  'content': _submissionContent(nonempty: true),
});

final _submissionItem = {
  ..._submissionObject({
    'itemKey': {
      ..._submissionLocalKey,
      'description': 'Unique within this submission.',
    },
    'kind': {
      'type': 'string',
      'enum': QuestionKind.values.map((k) => k.name).toList()
    },
    'stem': {
      ..._submissionContent(nonempty: true),
      'description': 'Non-empty visible content. Use text nodes for plain '
          'text and math nodes with raw LaTeX for formulas.',
    },
    'options': {
      ..._submissionArray(_submissionOption, max: GeneratedLimits.optionCount),
      'description': 'singleChoice requires 2–26 options with unique optionKey '
          'values and labels. fillBlank and shortAnswer require [].',
    },
    'answer': {
      'oneOf': [_choiceAnswer, _contentAnswer],
      'description': 'singleChoice uses type choice with exactly one '
          'optionKey from options. fillBlank and shortAnswer use type content '
          'with non-empty visible text or math.',
    },
    'explanation': {
      'anyOf': [
        _submissionContent(),
        {'type': 'null'},
      ],
      'description': 'Use a node array for an explanation (possibly empty), '
          'or null for no explanation.',
    },
    'evidenceKeys': {
      ..._submissionArray(_submissionLocalKey,
          max: GeneratedLimits.evidenceKeyCount),
      'uniqueItems': true,
      'description': 'Use [] for uncited items. Non-empty keys must come from '
          'the App’s current approved generation evidence, never from a '
          'questionRef, fileRef, or passageRef.',
    },
  }),
  'if': {
    'properties': {
      'kind': {'const': QuestionKind.singleChoice.name},
    },
  },
  'then': {
    'properties': {
      'options': {'minItems': 2},
      'answer': _choiceAnswer,
    },
  },
  'else': {
    'properties': {
      'options': {'maxItems': 0},
      'answer': _contentAnswer,
    },
  },
};

final _submissionV1Schema = _submissionObject({
  'schemaVersion': {'type': 'integer', 'const': 1},
  'submissionKey': {
    ..._submissionLocalKey,
    'description': 'Client-chosen key for this batch, 1–64 ASCII token '
        'characters, starting with a letter or digit. Save it for '
        'get_question_proposal. Use a different key for a new batch.',
  },
  'requestedCount': {
    'type': 'integer',
    'minimum': 1,
    'maximum': GeneratedLimits.itemCount,
    'description': 'Intended number of questions. The App records the '
        'actual count separately if it differs.',
  },
  'items':
      _submissionArray(_submissionItem, min: 1, max: GeneratedLimits.itemCount),
});

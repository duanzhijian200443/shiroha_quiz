# 网页 Agent 制题与离线打包

将下面的要求交给制题 Agent。把最终 JSON 保存为 UTF-8 的 `questions.json`。

> 给用户生成 1–50 道题。按示例输出一个 JSON 对象，保留所有必填键。只使用文本、行内 LaTeX、块级 LaTeX 节点。不要把公式放进 Markdown 分隔符，也不要输出数据库 ID、目标题库、附件、历史作答或凭据。

- `itemKey` 在包内唯一。`optionKey` 在同一题内唯一。键长 1–64 个 ASCII 字符，以字母或数字开头，其余可用字母、数字、点、短横线、下划线。
- 单选有 2–26 项，选项标签非空、唯一，最多 32 个字符。答案为 `null` 或恰好引用一个本题选项。填空和简答固定用空选项数组，答案为 `null` 或 content 对象。
- `answer: null` 表示缺答，`{"type":"content","content":[]}` 表示显式空答案。`explanation: null` 表示缺少解析，`explanation: []` 表示显式空解析。段落内的文本与公式按数组顺序排列。

```json
{
  "schemaVersion": 1,
  "items": [
    {
      "itemKey": "q1", "kind": "singleChoice",
      "stem": [{"type":"text","text":"当 "},{"type":"inline_math","latex":"x=3"},{"type":"text","text":" 时，x 的平方是多少？"}],
      "options": [
        {"optionKey":"six","label":"A","content":[{"type":"text","text":"6"}]},
        {"optionKey":"nine","label":"B","content":[{"type":"inline_math","latex":"9"}]}
      ],
      "answer": {"type":"choice","optionKeys":["nine"]}, "explanation": []
    },
    {
      "itemKey": "q2", "kind": "fillBlank",
      "stem": [{"type":"text","text":"填写结果。"},{"type":"block_math","latex":"\\frac{1}{2}+\\frac{1}{2}=\\square"}],
      "options": [], "answer": {"type":"content","content":[{"type":"inline_math","latex":"1"}]}, "explanation": null
    },
    {
      "itemKey": "q3", "kind": "shortAnswer",
      "stem": [{"type":"text","text":"说明为什么两个奇数的和是偶数。"}],
      "options": [], "answer": null,
      "explanation": [{"type":"text","text":"可从奇数的一般形式入手。"}]
    }
  ]
}
```

从仓库根目录运行下面的命令，或下载[打包脚本](../../tool/content_snapshot/pack.py)后用 Python 3 离线运行。

```sh
python tool/content_snapshot/pack.py questions.json practice.shiroha-content
```

脚本核对 JSON 根结构、重复键、题数和大小，使用原始 UTF-8 字节计算大小与 SHA-256，并生成 manifest、包 ID 和创建时间。将生成的一个文件交给用户；重试时使用原包。Shiroha 在选包后执行完整的内容及选项引用校验，正式写入前由用户选择目标题库并审校。[快照契约 §16](agent-refactor/unified-access-and-content-exchange-v1.md#s16)

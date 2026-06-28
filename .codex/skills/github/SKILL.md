---
name: github
description: |
  Symphonyの`github_graphql`ツールを使ってGitHub GraphQL APIを操作する。
  Issue のコメント編集、Projects V2 のステータス変更、イントロスペクション等。
---

# GitHub GraphQL

Symphony の app-server セッション中に提供される `github_graphql` ツールを使って
GitHub GraphQL API を操作するスキル。

## ツールの使い方

`github_graphql` は Symphony が設定済みの GitHub トークンを使ってリクエストを送る。

入力:

```json
{
  "query": "GraphQL クエリまたはミューテーション",
  "variables": {
    "optional": "GraphQL 変数オブジェクト"
  }
}
```

ルール:

- 1回のツール呼び出しにつき1つの GraphQL オペレーションを送る。
- レスポンスにトップレベル `errors` 配列がある場合は失敗として扱う。
- 必要なフィールドだけを要求し、クエリを狭く保つ。

## イントロスペクション

不明なフィールドや型を調べるときに使う。

```graphql
query QueryFields {
  __type(name: "Query") {
    fields { name }
  }
}
```

```graphql
query MutationFields {
  __type(name: "Mutation") {
    fields { name }
  }
}
```

特定の型の構造を調べる:

```graphql
query TypeShape($name: String!) {
  __type(name: $name) {
    inputFields {
      name
      type { kind name ofType { kind name ofType { kind name } } }
    }
  }
}
```

## よく使うオペレーション

### Issue を番号で取得

```graphql
query IssueByNumber($owner: String!, $repo: String!, $number: Int!) {
  repository(owner: $owner, name: $repo) {
    issue(number: $number) {
      id
      number
      title
      body
      state
      url
      assignees(first: 10) { nodes { login } }
      labels(first: 30) { nodes { name } }
      comments(first: 50) {
        nodes {
          id
          body
          author { login }
          createdAt
          updatedAt
        }
      }
      createdAt
      updatedAt
    }
  }
}
```

### コメントを作成

```graphql
mutation AddComment($subjectId: ID!, $body: String!) {
  addComment(input: { subjectId: $subjectId, body: $body }) {
    commentEdge {
      node {
        id
        url
        body
      }
    }
  }
}
```

`$subjectId` は Issue の GraphQL ノード ID（`I_` で始まる）。
Issue 番号から取得するには先に `IssueByNumber` で `id` を取る。

### コメントを更新

```graphql
mutation UpdateComment($id: ID!, $body: String!) {
  updateIssueComment(input: { id: $id, body: $body }) {
    issueComment {
      id
      body
      updatedAt
    }
  }
}
```

`$id` はコメントの GraphQL ノード ID（`IC_` で始まる）。

### コメントを削除

```graphql
mutation DeleteComment($id: ID!) {
  deleteIssueComment(input: { id: $id }) {
    clientMutationId
  }
}
```

### Projects V2: プロジェクトとステータスフィールドを取得

Organization のプロジェクト:

```graphql
query ProjectMeta($owner: String!, $number: Int!) {
  organization(login: $owner) {
    projectV2(number: $number) {
      id
      title
      field(name: "Status") {
        ... on ProjectV2SingleSelectField {
          id
          options { id name }
        }
      }
    }
  }
}
```

User のプロジェクト（個人アカウント）:

```graphql
query ProjectMetaUser($owner: String!, $number: Int!) {
  user(login: $owner) {
    projectV2(number: $number) {
      id
      title
      field(name: "Status") {
        ... on ProjectV2SingleSelectField {
          id
          options { id name }
        }
      }
    }
  }
}
```

### Projects V2: Issue のプロジェクトアイテム ID を取得

ステータス変更にはプロジェクトアイテム ID が必要。Issue のノード ID から取得:

```graphql
query ProjectItems($projectId: ID!, $first: Int!, $after: String) {
  node(id: $projectId) {
    ... on ProjectV2 {
      items(first: $first, after: $after) {
        nodes {
          id
          fieldValues(first: 20) {
            nodes {
              ... on ProjectV2ItemFieldSingleSelectValue {
                name
                field { ... on ProjectV2SingleSelectField { name } }
              }
            }
          }
          content {
            ... on Issue {
              number
              title
            }
          }
        }
        pageInfo { hasNextPage endCursor }
      }
    }
  }
}
```

### Projects V2: ステータスを変更

```graphql
mutation UpdateStatus($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
  updateProjectV2ItemFieldValue(input: {
    projectId: $projectId
    itemId: $itemId
    fieldId: $fieldId
    value: { singleSelectOptionId: $optionId }
  }) {
    projectV2Item { id }
  }
}
```

手順:
1. `ProjectMeta` でプロジェクト ID、Status フィールド ID、各オプション ID を取得
2. `ProjectItems` で対象 Issue のアイテム ID を取得
3. `UpdateStatus` で変更先の `optionId` を指定して実行

### 認証中のユーザーを確認

```graphql
query Viewer {
  viewer {
    login
    id
  }
}
```

## 使い分けのルール

- Issue のコメント操作は `github_graphql` で行う。
- ステータス変更は Projects V2 ミューテーション経由で行う（ラベルは使わない）。
- PR 操作（作成・マージ・レビュー）は `gh` CLI を優先する。
  GraphQL が必要な場合のみ `github_graphql` を使う。
- シェルで `curl` + トークンを直接使わない。認証は Symphony が管理する。
- Issue の GraphQL ノード ID（`I_...`）とコメント ID（`IC_...`）を混同しないこと。

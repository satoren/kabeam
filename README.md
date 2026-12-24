# kabeam

cargo fuzz風の、Elixir / Erlang向けカバレッジ誘導ファザー（試作版）。依存ライブラリなし。

## まず動作確認

```sh
mix test
```

## 使い方

対象プロジェクトの `mix.exs` に追加します。

```elixir
{:kabeam, path: "../kabeam", only: [:dev, :test], runtime: false}
```

```sh
mix fuzz.add parser            # fuzz/parser.exs を作る
mix fuzz.run parser            # 最初の問題が見つかるまで実行
mix fuzz.run parser --max-time 60 --keep-going
mix fuzz.run parser fuzz/artifacts/parser/error-xxxx   # 再現
```

ターゲットの例:

```elixir
defmodule Fuzz.Parser do
  use Kabeam.Target, instrument: [MyApp.Parser], allow: [ArgumentError]

  @impl true
  def fuzz(data), do: MyApp.Parser.parse(data)
end
```

初期シードは `fuzz/corpus/parser/` に好きな名前のファイルで置きます。

## 仕組み

1. BEAMファイルのdebug infoからErlang抽象コードを取り出し、全clauseの先頭にカウンタを挿入してメモリ上で差し替える
2. コード中の文字列・整数リテラルを辞書として使う
3. 新しい分岐、または実行回数の桁が変わった入力をコーパスに残して変異させる
4. 例外、exit、throw、ハング、ヒープ超過、atomリークを検出し、入力を最小化して保存する

## 制約

- 単一プロセスで順に実行する（並列化なし）
- `and` / `or` やガード内の条件は個別の分岐として数えない
- NIFのクラッシュはVMごと落ちるため捕捉できない。NIFを読み込むモジュールは計装しない
- atomリークを見つけると `--keep-going` でも停止する。続けるとatom表があふれてVMごと落ちるため
- 例外の種類と、計装したモジュール内の発生位置が同じクラッシュは、同じバグとして1件だけ報告する
- ヒープ上限は、ヒープ外に置かれる大きなバイナリを数えない
- ターゲットが起動した別プロセスのクラッシュは、リンクしていなければ検出しない
- atomリークの再現には同じ入力1件では足りない。再現実行では `OK` と表示される

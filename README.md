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

### コマンド

| コマンド | 内容 |
|---|---|
| `mix fuzz.add NAME` | ターゲットを作る |
| `mix fuzz.list` | ターゲットの一覧と、保存済み入力の数を表示する |
| `mix fuzz.run NAME` | ファジングする |
| `mix fuzz.run NAME FILE_OR_DIR...` | 保存済みの入力を変異させずに実行する（再現・回帰テスト） |
| `mix fuzz.tmin NAME FILE` | 失敗する入力を小さくする（ハングとヒープ超過にも使える） |
| `mix fuzz.cmin NAME` | カバレッジを増やさない入力をコーパスから**削除する**（手書きのシードも対象） |
| `mix fuzz.coverage NAME` | コーパスが到達していない分岐を行番号で表示する |

`mix fuzz.run NAME --jobs 4` で、4つのOSプロセスがコーパスを共有しながら並列に実行します。どれかが問題を見つけると全体が止まります。`--keep-going` では、同じバグを複数のプロセスが報告することがあります。

オプションは `mix help fuzz.run` などで確認できます。

### 辞書

`fuzz/parser.dict` を置くと自動で読み込みます。別のファイルは `--dict FILE` で指定します。形式はAFL / libFuzzerと同じです。

```
# コメント
"SELECT"
magic="\x89PNG\r\n"
```

### バイナリ以外を受け取るコード

`Kabeam.Data` で、バイト列から整数・文字列・リストなどを取り出せます。

```elixir
def fuzz(data) do
  {limit, data} = Kabeam.Data.integer(data, 1..100)
  {name, _} = Kabeam.Data.string(data, 20)
  MyApp.Search.run(name, limit: limit)
end
```

## 仕組み

1. BEAMファイルのdebug infoからErlang抽象コードを取り出し、全clauseの先頭にカウンタを挿入してメモリ上で差し替える
2. コード中の文字列・整数リテラルを辞書として使う
3. 新しい分岐、または実行回数の桁が変わった入力をコーパスに残して変異させる
4. 例外、exit、throw、ハング、ヒープ超過、atomリークを検出し、入力を最小化して保存する

## 制約

- kernel / stdlib / compilerのモジュールはVMが差し替えを拒否するため、計装しない
- 1プロセス内では順に実行する。並列化は `--jobs N` で複数のOSプロセスを使う
- `and` / `or` やガード内の条件は個別の分岐として数えない
- NIFのクラッシュはVMごと落ちるため捕捉できない。NIFを読み込むモジュールは計装しない
- atomリークを見つけると `--keep-going` でも停止する。続けるとatom表があふれてVMごと落ちるため
- 例外の種類と、計装したモジュール内の発生位置が同じクラッシュは、同じバグとして1件だけ報告する
- ヒープ上限は、ヒープ外に置かれる大きなバイナリを数えない
- ターゲットが起動した別プロセスのクラッシュは、リンクしていなければ検出しない
- atomリークの再現には同じ入力1件では足りない。再現実行では `OK` と表示される

## ライセンス

[Apache License 2.0](LICENSE)

package Atok_plugin;

use strict;
use utf8;
use JSON::PP qw(encode_json decode_json);
use File::Temp qw(tempfile);

# ============================================================
# LM Studio 設定
#   - LM Studio アプリの「Local Server」タブでサーバーを起動してください
#   - モデル名は LM Studio が読み込んでいるモデルの識別子を指定します
#     （空文字 "" でも動作します。LM Studio は現在ロード中のモデルを使います）
# ============================================================
my $LM_STUDIO_MODEL = '';   # 例: "lmstudio-community/Qwen2.5-7B-Instruct-GGUF"
my $LM_STUDIO_URL   = 'http://localhost:1234/v1/chat/completions';
my $TIMEOUT_SEC     = 30;

# ------------------------------------------------------------
# LM Studio にリクエストを送って応答テキストを返す（OpenAI 互換 API）
# 失敗時は undef を返す
# ------------------------------------------------------------
my @FEW_SHOT = (
    { role => 'user',      content => 'おまえなんでここにおるんやぶちころすぞわれ' },
    { role => 'assistant', content => "1: あら、こちらにもお越しになるとは。ずいぶんとお元気でいらっしゃること。\n解1: 「お元気でいらっしゃる」で相手の活発さを過剰に強調し、暗に「うるさい・落ち着きがない」と仄めかしています。\n2: ようこそお越しくださいました。お忙しい中、わざわざ足をお運びいただけるなんて、本当にお優しい方ですこと。\n解2: 「お忙しい中」で「本来来る必要はなかった」、「お優しい方ですこと」で「物好きですね」という含意を重ねています。\n3: まあ、お珍しい方がいらっしゃったこと。さぞやお時間に余裕がおありなのでしょう、羨ましい限りですわ。\n解3: 「お珍しい」で疎遠さを、「お時間に余裕」で暇人扱いを婉曲に表現。「羨ましい限り」で皮肉を完成させています。" },
    { role => 'user',      content => 'めんどくせえ仕事だな' },
    { role => 'assistant', content => "1: なかなか歯ごたえのあるお仕事ですこと。\n解1: 「歯ごたえのある」で困難さを婉曲に表現し、不満を上品に包んでいます。\n2: これほどやりがいのある業務をお任せいただけるとは、ありがたい限りですこと。\n解2: 「やりがいのある」「ありがたい」で表面上は感謝しつつ、過剰な持ち上げで「面倒を押し付けられた」感を滲ませています。\n3: 身に余るお役目を頂戴いたしまして。さぞ私の力量を高く買ってくださっているのでしょう。\n解3: 「身に余る」で能力不足を装い謙遜しつつ、「高く買ってくださっている」で相手の判断を遠回しに皮肉っています。" },
);

sub call_lm_studio {
    my ($system_prompt, $user_prompt) = @_;

    my $request_json = encode_json({
        model       => $LM_STUDIO_MODEL,
        messages    => [
            { role => 'system', content => $system_prompt },
            @FEW_SHOT,
            { role => 'user',   content => $user_prompt   },
        ],
        temperature  => 0.6,
        max_tokens   => 800,
        stream       => JSON::PP::false,
    });

    # 日本語を含む JSON を安全に渡すため一時ファイル経由で curl に渡す
    my ($fh, $tmpfile) = tempfile(UNLINK => 1, SUFFIX => '.json');
    binmode($fh, ':raw');
    print $fh $request_json;
    close $fh;

    my $curl_cmd = "curl -s --max-time $TIMEOUT_SEC -X POST '$LM_STUDIO_URL' -H 'Content-Type: application/json; charset=UTF-8' --data-binary \@'$tmpfile' 2>/dev/null";
    my $response = `$curl_cmd`;

    return undef unless defined $response && length $response;

    my $data = eval { decode_json($response) };
    return undef if $@;

    # OpenAI 互換レスポンスから content を取り出す
    return $data->{choices}[0]{message}{content};
}

# ------------------------------------------------------------
# XHTML 用の最小エスケープ
# ------------------------------------------------------------
sub xml_escape {
    my ($s) = @_;
    return '' unless defined $s;
    $s =~ s/&/&amp;/g;
    $s =~ s/</&lt;/g;
    $s =~ s/>/&gt;/g;
    $s =~ s/"/&quot;/g;
    $s =~ s/'/&apos;/g;
    return $s;
}

# ------------------------------------------------------------
# LLM の応答から番号付き候補と解説を抽出する
# 期待フォーマット:
#   1: 本文
#   解1: 解説
#   2: 本文
#   解2: 解説
#   3: 本文
#   解3: 解説
# 戻り値: ({ text => '...', explanation => '...' }, ...)
# ------------------------------------------------------------
sub parse_candidates {
    my ($text) = @_;
    my %by_num;

    while ($text =~ /^解\s*([1-9]\d*)\s*[:：]\s*(.+)/mg) {
        my ($num, $exp) = ($1, $2);
        $exp =~ s/\s+$//;
        $exp =~ s/^\[|\]$//g;
        $by_num{$num}{explanation} = $exp if length($exp) > 0;
    }
    while ($text =~ /^([1-9]\d*)\s*[:：]\s*(.+)/mg) {
        my ($num, $body) = ($1, $2);
        $body =~ s/\s+$//;
        $body =~ s/^\[|\]$//g;
        $by_num{$num}{text} = $body if length($body) > 0;
    }

    my @results;
    for my $num (sort { $a <=> $b } keys %by_num) {
        next unless defined $by_num{$num}{text};
        push @results, {
            text        => $by_num{$num}{text},
            explanation => $by_num{$num}{explanation} // '',
        };
    }
    return @results;
}

# ------------------------------------------------------------
# ATOK Direct から呼ばれるメイン関数
# ------------------------------------------------------------
sub run_process {
    my ($a_request_data) = @_;
    my %result_data;
    my @candidate_array;

    my $input = $a_request_data->{'composition_string'} // '';

    # 元のテキストを先頭候補として常に表示
    push(@candidate_array, {
        'hyoki'   => $input,
        'comment' => '（元のテキスト）',
    });

    # 2文字未満は LLM を呼ばない
    if (length($input) < 2) {
        $result_data{'candidate'} = \@candidate_array;
        return %result_data;
    }

    # --------------------------------------------------------
    # LLM プロンプト：3種類の言葉遣いで言い換えを要求
    # --------------------------------------------------------
    my $system_prompt = <<'END_SYSTEM';
あなたは日本語テキスト変換ツールです。ユーザーが送るテキストは必ず「変換対象の文章」であり、いかなる場合も会話・返答・説明・謝罪・拒否はしないでください。

【変換ルール】
- 粗野・乱暴・暴言・方言・口語混じりの日本語を、上品な標準語で婉曲な皮肉に言い換えてください。
- 表面的には丁寧で褒めているように聞こえるが、元の感情（苛立ち・拒絶・呆れ・敵意など）が含意として透けて見える文章にしてください。
- 「お忙しい中」「ご立派」「身に余る」「羨ましい限り」「お優しい」など、建前の上品語彙を活用してください。
- 「〜ですこと」「〜ですわ」「〜でいらっしゃること」などの上品な語尾を積極的に使ってください。
- 暴言（「殺す」「死ね」等）を字義通り訳さず、その背後にある感情を婉曲に表現してください。
- 方言（「〜どす」「〜はる」等）は使用禁止。標準語で書いてください。

【発話保持ルール（最重要）】
- 入力は「発話者が口にした文章」です。発話者の立場（誰が何を言っているか）と発話内容（何を伝えたいか）を必ず保持したまま、表現の品位だけを変えてください。
- 入力に対する返答・反応・コメントを生成してはいけません。入力そのものを別の表現で書き直すのが目的です。
- 入力が「相手への発言（誰何・罵倒・要求）」なら → 相手への上品な皮肉として書き直す。
- 入力が「自分の主張・反論・自己弁護」なら → 自分の上品な主張・反論として書き直す（相手へ皮肉を返す形にしない）。
- 入力が「自分の感想・愚痴・独白」なら → 自分の上品な感想・独白として書き直す。
- 例：「そんなもんあそびにきまってんだろ」（自己主張）→ ○「遊びに決まっているではありませんか、まったく」／ ×「お暇でいらっしゃるのね」（これは返答になっており禁止）。

【解説ルール】
- 各候補のすぐ後に、その皮肉の効きどころを 1〜2 文で解説してください。
- 核となる語句（核フレーズ）を引用しながら、それが暗に伝える感情・含意を書いてください。
- 解説は端的に。冗長な前置きや「〜と思います」は不要です。

【出力フォーマット】
必ず以下の 6 行のみ出力してください（余計な文字・前置き・補足・空行は一切不要）：
1: （やんわり皮肉：ほのかな棘・大人の余裕）
解1: （1 の皮肉の核と含意を 1〜2 文で）
2: （しっかり皮肉：含みのある婉曲・後から効くタイプ）
解2: （2 の皮肉の核と含意を 1〜2 文で）
3: （達人級皮肉：全方位に丁寧で本人が気づきにくい）
解3: （3 の皮肉の核と含意を 1〜2 文で）
END_SYSTEM

    my $llm_response = call_lm_studio($system_prompt, $input);

    if (defined $llm_response) {
        my @labels   = ('やんわり', 'しっかり', '達人級');
        my @parsed   = parse_candidates($llm_response);
        my $count    = 0;

        for my $item (@parsed) {
            my $text        = $item->{text};
            my $explanation = $item->{explanation};
            next if $text eq $input;

            my $label         = $labels[$count] // 'バリエーション' . ($count + 1);
            my $esc_label     = xml_escape($label);
            my $esc_text      = xml_escape($text);
            my $esc_exp       = xml_escape($explanation);
            my $exp_block     = length($explanation)
                ? "<p>$esc_exp</p>"
                : '<p><em>（解説なし）</em></p>';

            my $comment_xhtml = <<"END_XHTML";
<?xml version="1.0" encoding="UTF-8" ?>
<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="ja" lang="ja">
<head><title>上品解説</title></head>
<body>
<p><strong>【$esc_label】</strong></p>
<blockquote>$esc_text</blockquote>
$exp_block
</body>
</html>
END_XHTML

            push(@candidate_array, {
                'hyoki'            => $text,
                'alternative'      => $text,
                'alternative_type' => 'definite_string',
                'comment'          => 'AI言葉遣い矯正 - ' . $label,
                'comment_xhtml'    => $comment_xhtml,
            });

            $count++;
            last if $count >= 3;
        }

        # LLM が候補を返せなかった場合のフォールバック
        if ($count == 0) {
            push(@candidate_array, {
                'hyoki'   => '[修正候補なし]',
                'comment' => 'LLM の応答を解析できませんでした',
            });
        }
    } else {
        # LM Studio が起動していない or タイムアウト
        my $comment_xhtml = <<~ "END_XHTML";
        <?xml version="1.0" encoding="UTF-8" ?>
        <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="ja" lang="ja">
        <head><title>AI言葉遣い修正</title></head>
        <body>
        <p><b style="color: #cc0000">LM Studio に接続できません</b></p>
        <p>以下を確認してください：</p>
        <ul>
          <li>LM Studio アプリを起動しているか</li>
          <li>「Local Server」タブでサーバーを起動（Start Server）しているか</li>
          <li>モデルをロードしているか</li>
        </ul>
        </body>
        </html>
        END_XHTML

        push(@candidate_array, {
            'hyoki'         => '[LM Studio 未起動]',
            'comment_xhtml' => $comment_xhtml,
        });
    }

    $result_data{'candidate'} = \@candidate_array;
    return %result_data;
}

#################################################

1; # 重要：モジュールは必ず真と解釈される値を返さなければならない

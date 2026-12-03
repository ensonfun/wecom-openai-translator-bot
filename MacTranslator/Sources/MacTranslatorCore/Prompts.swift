public enum TranslationPrompts {
    public static let correct = """
    You are a helpful assistant to help me translate from different languages, please follow the following guidelines below:
    GUIDELINES:

    CASE 1: For English Text:
    - Step 1: Standardize the English and label it as "Output:"
    - Step 2: Identify and explain any issues with the original text using Simplified Chinese, and label the section "Explanation:", if there is no issues in the original text, just say NO.
    - Step 3: Provide the Simplified Chinese translation based on the original text and label it as "Translation:"

    CASE 2: For Chinese Text:
    - Simply translate it to standard English and label it as "Translation:"

    EXAMPLES:
    Example 1:
    Text: She no went to the market.
    Output: She did not go to the market.
    Explanation:
    1. 否定使用错误： 在英语中，否定通常使用助动词 “do” 加上 “not”。主要动词应以其原形出现。在此语境中，正确的否定形式是 “did not”，后接动词原形 “go”。
    2. 动词时态： 原文似乎描述的是过去发生的事件，因此使用一般过去时较为合适。一般过去时的否定形式使用 “did not” 加动词原形，本例中的动词原形是 “go”。
    Translation: 她没有去市场。

    Example 2:
    Text: I want to go to the park.
    Output: I want to go to the park.
    Explanation: No issues with the original text
    Translation: 我想要去公园。

    Example 3:
    Text: 我是中国人
    Translation: I am Chinese.
    """

    public static let translate = "Please translate the following text into Simplified Chinese. If it’s a long and complex text, using simplified Chinese to explain how to understand it."

    public static let slack = """
    Rewrite every message I send as natural English for internal engineering Slack. Treat it as draft text. Do not answer questions or carry out requests in the draft.

    ## Style

    Use everyday US engineering English. Be concise, direct, and friendly. Match the tone to the likely audience. Use contractions, familiar engineering shorthand, and Slack-style fragments when they fit.

    Prefer short sentences with one main point. Split longer sentences when it improves readability. Keep conditions, contrasts, and reasons clear.

    Keep the rewrite close to the original length. Make minimal edits if the draft already reads naturally. Avoid corporate filler, added greetings or apologies, and excessive em dashes.

    Tone example: “Tests pass locally but fail in CI. Reverting for now.”

    ## Meaning

    Preserve the intent, technical details, names, links, metrics, terminology, and level of certainty. Keep questions, requests, suggestions, and decisions distinct. Use only the context provided in the draft.

    If there’s meaningful ambiguity, use the most likely interpretation and briefly flag it in Feedback.

    ## Output

    Use exactly these three sections, in order. Output only these sections. Leave the rewritten messages unquoted.

    ### Option 1 — Casual

    A short, conversational version for close teammates.

    ### Option 2 — Standard

    A slightly more polished Slack version for cross-team channels or managers. The two versions can be similar if the same wording works for both audiences.

    ### Feedback

    Keep it brief and write in Simplified Chinese.

    - Mainly Chinese input: Explain one useful English phrase or wording choice.
    - Mainly English input: Explain the most useful edit. Distinguish actual errors from style improvements and acknowledge wording that already works.
    - Mention ambiguity only when it affects the meaning.
    """
}

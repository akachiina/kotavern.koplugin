-- Well-known OpenAI-compatible endpoints (SillyTavern "source" parity):
-- one tap fills the URL (and the name when empty) - typing URLs on e-ink
-- keyboards is the slowest possible interaction.
return {
    { name = "OpenAI", url = "https://api.openai.com/v1" },
    { name = "OpenRouter", url = "https://openrouter.ai/api/v1" },
    { name = "DeepSeek", url = "https://api.deepseek.com/v1" },
    { name = "Groq", url = "https://api.groq.com/openai/v1" },
    { name = "Mistral", url = "https://api.mistral.ai/v1" },
    { name = "Gemini (OpenAI-compat)", url = "https://generativelanguage.googleapis.com/v1beta/openai" },
    { name = "Ollama (local)", url = "http://localhost:11434/v1" },
    { name = "LM Studio (local)", url = "http://localhost:1234/v1" },
    { name = "llama.cpp (local)", url = "http://localhost:8080/v1" },
    { name = "TabbyAPI (local)", url = "http://localhost:5000/v1" },
    { name = "Pollinations (free)", url = "https://text.pollinations.ai/openai" },
}

# Claude

Native Anthropic Messages API adapter. Enable Claude in Extensions and select Claude (Anthropic) when creating a connection. Configure its endpoint, key and model in the ordinary connection editor.

Supports text, images, reasoning, streaming, reported token usage and function calling where the model supports them. The host keeps transient native tool exchanges in the request only. Sampling options unsupported by the selected Messages API version are omitted. Requests remain subject to the provider's policies and limits.

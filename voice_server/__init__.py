"""SoloCoder's speech server: streaming speech-to-text and text-to-speech over WebSockets.

It runs on the GPU machine beside the LLM server (Basalt) and is what voice mode
talks to. The models load only when the server starts (`python -m voice_server`),
so importing this package needs no torch: the tests run it with fake engines.
See voice_server/README.md for the protocol.
"""

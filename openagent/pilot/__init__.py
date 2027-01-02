"""Pilot mode: the person talks, the agent works their Mac, about a second behind them.

The coding agent looks at the screen by calling a tool, waits, thinks, and calls another;
each step costs seconds. Here one model call is given a picture of the screen and writes
short commands, one a line, and each runs as its line ends. Then it is shown the result.

* ``commands``  the command lines, and the requests that need no model.
* ``hands``     the Swift helper that takes the pictures and moves the mouse.
* ``safety``    what is asked about first, and what is never done.
* ``runner``    the loop, as a run of the agent service like any other.

The idea of a model writing one command per line comes from Freefall
(https://github.com/walidboulanouar/freefall, MIT), and that of showing each target before
it is touched from Open Skydive (https://github.com/Valen-Team/open-skydive, Apache-2.0).
"""

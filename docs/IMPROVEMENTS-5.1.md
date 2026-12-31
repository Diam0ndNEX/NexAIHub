# NexCore 5.1: everything that is new or better

## The terminal on the laptop
1. A real Windows console behind every terminal, so programs behave as at the laptop.
2. Several terminals at once, up to 16.
3. They keep running when the app is closed or the phone has no signal.
4. The same terminals on every paired device.
5. Programs can ask questions, and you can answer (yes/no, names, passwords).
6. All colours: 16, 256 and exact ones; bold, italic, underlined, crossed out.
7. Progress bars move in their line instead of printing hundreds of lines.
8. Full-screen programs work (editors, monitors, menus, the Hermes command line).
9. No time limit any more. Before, a command was stopped after a minute.
10. Ctrl+C, Ctrl+D, Ctrl+Z and all others really reach the program.
11. Choose the shell: PowerShell 7, Windows PowerShell, Command Prompt, Git Bash, Linux (WSL).
12. Python, Node.js and Hermes can be opened directly.
13. Your own PowerShell profile and prompt are used.
14. Folders, variables and activated environments stay between commands.
15. The app knows the folder a terminal is in.
16. It knows which command is running and for how long.
17. It knows how each command ended.
18. The progress a program reports shows in its tab.
19. After a lost connection, exactly what was missed is sent.
20. The window size follows the device, and programs adapt to it.
21. `nexcore terminal --on` and `--off` instead of editing config.json.

## The terminal in the app
22. Tabs with a sign: working, done, failed, ended.
23. Tabs show the folder or the running program by themselves.
24. Own names for terminals.
25. Colours for terminals.
26. Drag tabs into another order.
27. Two terminals side by side on the iPad.
28. A list of all terminals with folder and state.
29. Open another terminal in the same folder.
30. Start an ended terminal again in the same folder.
31. Close all others, or all that have ended.
32. A question before closing one that is still working.
33. A row of keys above the keyboard: esc, tab, ctrl, alt, arrows and more.
34. Choose those keys and their order, from more than 60.
35. F1 to F12, Home, End, Page up and down, Insert, Delete.
36. Arrow keys repeat while you hold them.
37. A real keyboard works completely, with all combinations.
38. ⌘T new, ⌘W close, ⇧⌘] and ⇧⌘[ next and previous, ⌘D side by side.
39. Pinch to change the letter size, also ⌘+ and ⌘-.
40. Fixed widths of 80, 100, 120 or 160 columns, for wide tables.
41. Eight colour schemes, one of them light.
42. Three fonts and three line spacings.
43. Cursor as block, bar or underline, blinking or not.
44. The bell as a tap, a flash, both or nothing.
45. Hold and drag to select, by word first.
46. Double tap selects a word, triple tap the whole line.
47. Copy, paste, and a question before pasting several lines.
48. Paste several lines as one.
49. Copy at once when selecting (setting).
50. "Ask the model" about what is selected.
51. "Explain the last output" sends it to the chat.
52. Copy only the last command's output.
53. Copy everything, or share it as a text file.
54. Search in a terminal, with all places marked.
55. Jump from command to command.
56. A coloured mark shows how each command ended.
57. Tap a link to open it, also when it is broken over two lines.
58. Tap into the line you are typing to put the cursor there.
59. The mouse wheel and taps work in full-screen programs.
60. Swipe with two fingers to the next terminal.
61. A button back to the newest lines.
62. Scroll back through up to 50,000 lines.
63. Saved commands and the last commands of all terminals, to type or run with one tap.
64. Save a command from the history.
65. Forget the history. It is never written to disk.
66. An input line for long commands and dictation.
67. Full screen without the bars.
68. Clear everything, also on the laptop.
69. The screen stays on while a terminal is open (setting).
70. Programs can put text on your clipboard (setting).
71. Send a file from the phone into the terminal's folder; its path is typed for you.
72. Send a photo the same way.
73. Get a file from the terminal's folder.
74. Drop files onto a terminal on the iPad.
75. Lines and boxes are drawn without gaps.
76. Emoji, accents and Asian characters keep their place.
77. VoiceOver reads the screen.
78. Terminals are found by the search (⌘K).

## When something is done
79. A notification when a command that took over 10 seconds ends and nobody is looking.
80. The same as a push through ntfy, without the command itself.
81. A tap on the notification opens that terminal.
82. Notifications also show while the app is open.
83. New automations: when a long command in a terminal is done, or fails.
84. New automation action: shut the laptop down.
85. Siri and Shortcuts: "New terminal" and "Run in a terminal".
86. Hold the app's icon: new terminal, start everything, new chat, monitor.
87. Home shows what runs in the terminals.

## The rest of the app
88. Automations can be made, tried and switched in the app, not only in the browser.
89. Search in all logs at once, in the app.
90. The numbers in Monitor and on Home are sent live instead of asked for every time.
91. Tap a number in Monitor to see its graph.
92. Compare two graphs in one picture.
93. Export the numbers as a table (CSV). New: 2 hours.
94. Shut down, restart or sleep in 10 minutes to 8 hours.
95. The countdown shows on every device, and can be cancelled from any.
96. Let the laptop ring to find it.
97. Open a link on the laptop.
98. Hold a service to start, stop or restart it from the list.
99. Logs: only errors, letter size, long lines unbroken.
100. Logs: "Explain with the model".
101. Processes: search, and 50 instead of 30.
102. Timeline: search and share. Checkup: share.
103. Saved commands: search, duplicate, run in a terminal of their own.
104. Schedules: "Run now".
105. Choose the cards on Home and their order.
106. Updating or restarting the bridge warns when terminals are open.
107. Processes say what each Python is there for, and which service it belongs to.
108. NexCore no longer starts a Python every few seconds to ask Hermes how it is.
109. NexCore knows that the Hermes dashboard is outdated, says so, and copes with the gateway taking over its port.

## Fixed
110. Live events showed one event late: an alert only came through when something else happened.
111. Text in the chat ran one piece behind.
112. Rare characters could cut off a live event or a piece of a reply.

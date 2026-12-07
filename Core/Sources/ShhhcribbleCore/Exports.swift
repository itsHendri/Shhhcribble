// ShhhcribbleCore is the text pipeline on top of the library. Re-exporting the
// library means `import ShhhcribbleCore` still brings in everything, so the Mac
// app and the iPhone app need no change; a widget can import only
// ShhhcribbleLibrary and leave the pipeline out.
@_exported import ShhhcribbleLibrary

import MacAudioSyncKit

if CommandLineMode.shouldRun(CommandLine.arguments) {
    CommandLineMode.run(CommandLine.arguments)
} else {
    MacAudioSyncApp.main()
}

on run argv
    set outputPath to item 1 of argv
    set expectedID to item 2 of argv
    set expectedTitle to item 3 of argv
    with timeout of 4 seconds
        tell application id "com.apple.Music"
            if not running then return
            set activeTrack to current track
            if name of activeTrack is not expectedTitle then return
            if expectedID is not "" and persistent ID of activeTrack is not expectedID then return
            if (count artworks of activeTrack) is 0 then return
            set imageBytes to raw data of artwork 1 of activeTrack
        end tell
    end timeout
    set outputFile to open for access (POSIX file outputPath) with write permission
    try
        set eof outputFile to 0
        write imageBytes to outputFile
        close access outputFile
    on error messageText number errorNumber
        close access outputFile
        error messageText number errorNumber
    end try
end run

@{
    Server = @{
        # Units send their status about every 30 s. Pode's default limit of 30 s
        # would close these permanent connections between two messages.
        Request = @{ Timeout = 180 }
    }
}

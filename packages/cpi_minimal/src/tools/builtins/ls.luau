return searchTool('ls',
    "List directory contents. Returns entries sorted alphabetically, with '/' suffix for directories. Includes dotfiles. Output is truncated to 500 entries or 50KB (whichever is hit first).",
    {type='object', properties={
        path={type='string', description="Directory to list (default: current directory)"},
        limit={type='number', description="Maximum number of entries to return (default: 500)"}
    }})

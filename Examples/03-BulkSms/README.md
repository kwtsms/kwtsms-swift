# Bulk SMS

Demonstrates sending to many numbers (>500) with automatic batching.
The client splits numbers into batches of 500, waits 0.5 seconds between batches,
and retries ERR013 (queue full) with exponential backoff.

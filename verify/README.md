# basilisk-verify

Is the code on chain the code in this repository? An audit of the wrong code is worth nothing, so this is the first
thing to check, for Basilisk or any other contract.

```bash
npx basilisk-verify artifact 0xAddress out/Basilisk.sol/Basilisk.json --rpc "$RPC_URL"
npx basilisk-verify compare  0xAddressA 0xAddressB --rpc "$RPC_URL" --rpc-b "$OTHER_RPC_URL"
```

It compares runtime bytecode. Three things may differ without being a different program, and it treats each of them
openly:

- **Compiler metadata** at the end of the code. It is ignored, unless you ask for `--exact`.
- **Immutables** are zero in a build and filled in at deployment. The positions come from the compiler, and the values
  found on chain are printed. Check them: they are part of what the contract does.
- **Library addresses** are handled the same way.

Everything else has to be identical. For a proxy, check the implementation, and check who can replace it.

Exit status: 0 match, 1 mismatch, 2 error.

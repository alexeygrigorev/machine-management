#!/usr/bin/env python3
from zone_parity import CheckError, main

if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    except CheckError as error:
        raise SystemExit(str(error)) from None
    except Exception as error:
        # Dependencies can include record values or authorization headers in errors.
        raise SystemExit(f"Zone parity failed ({type(error).__name__}); no raw response printed.") from None

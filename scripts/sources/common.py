"""Shared by the source readers: strict JSON, diagnostics and argument parsing."""
import argparse
import json
import sys


class SourceError(Exception):
    """An expected failure. The message must never quote source content or credentials."""


class Arguments(argparse.ArgumentParser):
    def __init__(self, **options):
        super().__init__(allow_abbrev=False, **options)

    def error(self, message):
        # The default message echoes the arguments, which may hold a misplaced secret.
        self.print_usage(sys.stderr)
        self.exit(2, "cqlbase: invalid arguments\n")


def positive(text):
    number = int(text)
    if number < 1:
        raise ValueError
    return number


def parse_json(data, number=float):
    """Parse one complete document. The number function receives the original digits."""
    def reject_duplicates(pairs):
        result = dict(pairs)
        if len(result) != len(pairs):
            raise SourceError("duplicate key in a JSON object")
        return result

    def reject_constant(_):
        raise SourceError("NaN and Infinity are not JSON")

    try:
        text = data.decode("utf-8") if isinstance(data, bytes) else data
        return json.loads(text, object_pairs_hook=reject_duplicates, parse_int=number,
                          parse_float=number, parse_constant=reject_constant)
    except (ValueError, RecursionError) as cause:
        where = f" at line {cause.lineno} column {cause.colno}" \
            if isinstance(cause, json.JSONDecodeError) else ""
        raise SourceError(f"malformed JSON{where}") from None


def run(main):
    try:
        main()
    except SourceError as cause:
        sys.exit(f"cqlbase: {cause}")
    except OSError as cause:
        sys.exit(f"cqlbase: {cause.strerror or type(cause).__name__}")
    except Exception as cause:  # A traceback could quote a URL or a response.
        sys.exit(f"cqlbase: unexpected {type(cause).__name__}")

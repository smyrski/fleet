import unittest
from typing import Any, Literal, Optional, Union

from fleet._schema import SchemaError, description_of, input_schema, type_to_schema


class TypeToSchemaTest(unittest.TestCase):
    def test_scalars(self):
        self.assertEqual(type_to_schema(str, "w"), {"type": "string"})
        self.assertEqual(type_to_schema(int, "w"), {"type": "integer"})
        self.assertEqual(type_to_schema(float, "w"), {"type": "number"})
        self.assertEqual(type_to_schema(bool, "w"), {"type": "boolean"})
        self.assertEqual(type_to_schema(type(None), "w"), {"type": "null"})

    def test_optional_and_unions(self):
        self.assertEqual(type_to_schema(Optional[int], "w"), {"type": ["integer", "null"]})
        self.assertEqual(type_to_schema(int | None, "w"), {"type": ["integer", "null"]})
        self.assertEqual(
            type_to_schema(Union[int, str], "w"),
            {"anyOf": [{"type": "integer"}, {"type": "string"}]},
        )
        self.assertEqual(
            type_to_schema(int | str | None, "w"),
            {"anyOf": [{"type": "integer"}, {"type": "string"}, {"type": "null"}]},
        )
        self.assertEqual(
            type_to_schema(Optional[Literal["a"]], "w"),
            {"anyOf": [{"enum": ["a"]}, {"type": "null"}]},
        )

    def test_containers(self):
        self.assertEqual(type_to_schema(list, "w"), {"type": "array"})
        self.assertEqual(type_to_schema(list[str], "w"), {"type": "array", "items": {"type": "string"}})
        self.assertEqual(type_to_schema(dict, "w"), {"type": "object"})
        self.assertEqual(
            type_to_schema(dict[str, int], "w"),
            {"type": "object", "additionalProperties": {"type": "integer"}},
        )
        self.assertEqual(
            type_to_schema(list[list[bool]], "w"),
            {"type": "array", "items": {"type": "array", "items": {"type": "boolean"}}},
        )
        self.assertEqual(type_to_schema(Literal["x", 1], "w"), {"enum": ["x", 1]})

    def test_rejections(self):
        with self.assertRaises(SchemaError):
            type_to_schema(Any, "w")
        with self.assertRaises(SchemaError):
            type_to_schema(dict[int, str], "w")
        with self.assertRaises(SchemaError):
            type_to_schema(set[int], "w")
        with self.assertRaises(SchemaError):
            type_to_schema(object, "w")


class InputSchemaTest(unittest.TestCase):
    def test_required_follows_defaults(self):
        def f(a: str, b: int = 3, c: Optional[str] = None, d: Optional[int] = None):
            pass

        self.assertEqual(
            input_schema(f),
            {
                "type": "object",
                "properties": {
                    "a": {"type": "string"},
                    "b": {"type": "integer", "default": 3},
                    "c": {"type": ["string", "null"], "default": None},
                    "d": {"type": ["integer", "null"], "default": None},
                },
                "required": ["a"],
            },
        )

    def test_optional_without_default_is_required(self):
        def f(a: Optional[int]):
            pass

        self.assertEqual(input_schema(f)["required"], ["a"])

    def test_no_parameters(self):
        def f():
            pass

        self.assertEqual(input_schema(f), {"type": "object", "properties": {}})

    def test_untyped_parameter_rejected(self):
        def f(a):
            pass

        with self.assertRaises(SchemaError):
            input_schema(f)

    def test_varargs_rejected(self):
        def f(*args: int):
            pass

        def g(**kwargs: int):
            pass

        with self.assertRaises(SchemaError):
            input_schema(f)
        with self.assertRaises(SchemaError):
            input_schema(g)

    def test_description_first_paragraph(self):
        def f():
            """First line
            continues   here.

            Second paragraph.
            """

        def g():
            pass

        self.assertEqual(description_of(f), "First line continues here.")
        self.assertEqual(description_of(g), "")


if __name__ == "__main__":
    unittest.main()

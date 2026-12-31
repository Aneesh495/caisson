module test_matrix_boundaries;

import caisson::math;

fn char literal_gf_mul(char left, char right) {
    uint a = (uint)left;
    uint b = (uint)right;
    uint product = 0;
    for (uint bit = 0; bit < 8; bit++) {
        if ((b & 1) != 0) product ^= a;
        b >>= 1;
        a <<= 1;
        if ((a & 0x100) != 0) a ^= 0x11D;
    }
    return (char)product;
}

fn void test_gf_product_polynomial_oracle() @test {
    for (uint a = 0; a < 256; a++) {
        for (uint b = 0; b < 256; b++) {
            assert(math::gf_mul((char)a, (char)b) == literal_gf_mul((char)a, (char)b));
        }
    }
}

fn void test_gf_power_large_signed_exponents() @test {
    int high = 2147483647;
    int low = -2147483647;
    for (uint a = 1; a < 256; a++) {
        char elem = (char)a;
        assert(math::gf_pow(elem, high) == math::gf_pow(elem, high % 255));
        assert(math::gf_pow(elem, low) == math::gf_pow(elem, low % 255));
    }
}

fn void test_matrix_empty_and_singular_fail_closed() @test {
    math::Matrix empty = math::matrix_init(0, 3);
    defer empty.free();
    assert(empty.rows == 0 && empty.cols == 0 && empty.data == null);

    math::Matrix singular = math::matrix_init(2, 2);
    defer singular.free();
    singular.set(0, 0, 1);
    singular.set(0, 1, 2);
    singular.set(1, 0, 1);
    singular.set(1, 1, 2);
    math::Matrix inv = singular.invert();
    defer inv.free();
    assert(inv.rows == 0 && inv.cols == 0 && inv.data == null);

    math::Matrix rectangular = math::matrix_init(2, 3);
    defer rectangular.free();
    math::Matrix bad_inverse = rectangular.invert();
    defer bad_inverse.free();
    assert(bad_inverse.rows == 0 && bad_inverse.data == null);

    math::Matrix bad_product = rectangular.multiply(singular);
    defer bad_product.free();
    assert(bad_product.rows == 0 && bad_product.data == null);
}

fn void test_cauchy_disjoint_field_domain() @test {
    math::Matrix edge = math::cauchy_matrix(128, 128);
    defer edge.free();
    assert(edge.rows == 128 && edge.cols == 128);
    for (uint i = 0; i < edge.rows; i++) {
        for (uint j = 0; j < edge.cols; j++) {
            char denominator = (char)(i ^ (128 + j));
            assert(literal_gf_mul(edge.get(i, j), denominator) == 1);
        }
    }

    math::Matrix invalid = math::cauchy_matrix(129, 128);
    defer invalid.free();
    assert(invalid.rows == 0 && invalid.data == null);
}

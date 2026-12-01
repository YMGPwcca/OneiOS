import unittest
from copy import deepcopy
from sm8850_stock_ab import compare, inventory

class StockAB(unittest.TestCase):
    def test_gates(self):
        a=dict(token="a",boot="a",profile="sm8850-rt",config={},runtime={"x":"1"},
               image={"kernel.kc":"2"},geometry=("720x1560","60","2"),bootargs=["cold"],
               cpu_periods_us=[10000],refresh_gate="OBSERVED_AT_LEAST_60_CLASS",
               prewarm=[],guest_ready=True,return_="deadline")
        a["return"]=a.pop("return_")
        b=deepcopy(a);b.update(token="b",boot="b",profile="sm8850-interactive")
        self.assertEqual(compare(a,b)["status"],"CONFIG_MATCH_DESCRIPTIVE_ONLY")
        self.assertFalse(compare(a,b)["qualified_60fps"])
        for key,value in (("runtime",{}),("geometry",("1080x2340","60","3")),
                          ("refresh_gate","LOW_OR_MIXED"),("prewarm",["oneios-prewarm=1"]),
                          ("cpu_periods_us",[20000]),("token","a")):
            with self.subTest(key=key):
                bad=deepcopy(b);bad[key]=value
                self.assertEqual(compare(a,bad)["status"],"NOT_COMPARABLE")
        with self.assertRaises(ValueError):
            inventory(("a"*64+"  kernel.kc\n")*2)

if __name__=="__main__":
    unittest.main()
